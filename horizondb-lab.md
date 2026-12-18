# Azure HorizonDB AI lab: document retrieval

## Using this guide

Connect to a new, dedicated Azure HorizonDB lab database on the **primary (read-write) endpoint** using the PostgreSQL extension for Visual Studio Code or your SQL client. Complete the prerequisites before Part 1. Never put passwords, access tokens, endpoints, or API keys in committed files.

Execute SQL blocks individually, in order, on the same connection with autocommit enabled. Do not execute the entire lab as one transaction. Stop on errors. Parts 1-3 create persistent objects; setup is run-once, and pipeline names are database-wide. Do not blindly rerun setup or run both walkthroughs sequentially against the same sink.

This guide and the [companion SQL](horizondb-ai-sql-queries-only.sql) use the same `default-embedding` model, `training_ai_lab` schema, and `training_document_retrieval` pipeline. Wait for the asynchronous run to commit and complete before Part 4.

## About this lab

This lab retrieves product listings from a Walmart catalog snapshot. The walkthrough loads 10 sample rows; the full [`data/walmart_products_sample.csv`](data/walmart_products_sample.csv) has 5,487 product and variant rows, and several rows can share a product URL. Prices and availability are snapshot metadata, not current shopping information.

You will load documents, chunk and embed them in a durable pipeline, validate the output, and compare DiskANN vector search, BM25 keyword search, and hybrid reciprocal rank fusion (RRF). The walkthrough stops at retrieval, not answer generation.

The queries are **unfiltered** and do not enforce team or tenant isolation. Production applications need stable source identity, access controls, citations, evaluation, monitoring, and a tested ingestion/update lifecycle. Copied source metadata does not enforce authorization.

## Prerequisites

### Step 1 - Create a dedicated cluster and database

Follow the [cluster quickstart](https://learn.microsoft.com/en-us/azure/horizondb/configure-maintain/quickstart-create-cluster). Allow your client IP through networking and connect to the primary endpoint. Azure resources and model calls may incur charges.

### Step 2 - Enable AI Model Management

Follow [AI Model Management setup](https://learn.microsoft.com/en-us/azure/horizondb/ai/ai-model-management#enable-ai-model-management). Managed models avoid endpoint and key configuration in this lab. Confirm the registered alias in Part 1; aliases are not guaranteed to exist on every instance.

For BYOM instead, use the optional registration templates in Part 1B and follow [manual model registration](https://learn.microsoft.com/en-us/azure/horizondb/ai/ai-functions#option-2-manual-setup-with-model-registry) in your approved local tooling. The retrieval lab needs an embedding deployment; chat and reranking registrations are optional extensions. Replace `default-embedding` consistently in the alias check, connectivity probe, pipeline, query embeddings, and `ai.search` call (`embedding_model`). Use the same model and 1,536 dimensions throughout. Registration does not validate endpoint credentials during preview; the connectivity probe is required before pipeline creation. Do not commit endpoint configuration or keys.

### Step 3 - Configure extensions and preloads

In the cluster parameter group, preserve all existing parameter values:

1. Allow the required extensions in `azure.extensions`: `vector`, `pg_diskann`, `azure_ai`, `pg_durable`, and `pg_textsearch`.
2. Add **both `pg_durable` and `pg_textsearch`** to `shared_preload_libraries`.
3. Apply the parameter group and complete any required restart before installing extensions.

If `CREATE EXTENSION pg_durable` reports that it must be loaded via `shared_preload_libraries`, fix the preload and restart first. See [durable functions](https://learn.microsoft.com/en-us/azure/horizondb/development/durable-functions) and [BM25 setup](https://learn.microsoft.com/en-us/azure/horizondb/ai/full-text-search#enable-pg_textsearch).

### Step 4 - Connect and check the API version

Use [the PostgreSQL extension for VS Code](https://learn.microsoft.com/en-us/azure/horizondb/development/vs-code-extension/vs-code-connect) or your SQL client. These examples follow the [AI pipelines documentation](https://learn.microsoft.com/en-us/azure/horizondb/ai/ai-pipelines), updated November 17, 2026, and require **`azure_ai` 2.5.6 or later**.

## Part 1: Verify prerequisites and the embedding model

Install and inspect the five required extensions:

```sql
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pg_diskann;
CREATE EXTENSION IF NOT EXISTS pg_textsearch;
CREATE EXTENSION IF NOT EXISTS pg_durable;
CREATE EXTENSION IF NOT EXISTS azure_ai;

SELECT extname, extversion
FROM pg_extension
WHERE extname IN ('vector', 'pg_diskann', 'pg_textsearch', 'pg_durable', 'azure_ai')
ORDER BY extname;

SELECT name, version, installed
FROM pg_available_extension_versions
WHERE name = 'azure_ai'
ORDER BY version;
```

Stop if `azure_ai` is older than 2.5.6. When 2.5.6 is available, an authorized administrator can run `ALTER EXTENSION azure_ai UPDATE TO '2.5.6';` on the primary in each database that needs upgrading, then recheck the installed version. Do not downgrade a newer version. If 2.5.6 is unavailable, wait for the service update.

The bundled migration preserves existing stored pipeline descriptors and source/sink tables. Do not recreate existing pipelines just for the builder renames. Update pipeline-creation scripts to use `ai.chunk_step`, `ai.embed_step`, `ai.extract_step`, `ai.generate_step`, `ai.rank_step`, and `ai.is_true_step`. Source/sink helpers and management function names are unchanged. See [AI schema migration](https://learn.microsoft.com/en-us/azure/horizondb/ai/migrate-ai-schema).

Builders return JSONB descriptors for deferred work. Unsuffixed `ai.embed`, `ai.generate`, `ai.extract`, `ai.rank`, and `ai.is_true` perform synchronous inference. Use named arguments: embedding builders take `input`, while direct embedding takes `text` and returns `real[]`, which must be cast to `vector` for distance operators.

## Part 1B: Register custom models in AIMM (Optional)

Skip registration when using managed models. These templates retain the optional chat, embedding, and reranking setup with generic placeholders. Uncomment only the registrations you need in approved local tooling, and replace the endpoint, deployment, and key placeholders there, not in Git. `NULL` selects the latest API version; BYOM uses `subscription-key` authentication.

```sql
-- Register a custom chat model from Microsoft Foundry.
-- SELECT model_registry.model_add(
--     'gpt-5-byom',
--     'https://<your-resource-name>.openai.azure.com/',
--     '<chat-deployment-name>',
--     'gpt-5.4',
--     NULL,
--     'subscription-key',
--     '<endpoint-key>'
-- );

-- Register a custom embedding model.
-- SELECT model_registry.model_add(
--     'text-embedding-3-small-byom',
--     'https://<your-resource-name>.openai.azure.com/',
--     '<embedding-deployment-name>',
--     'text-embedding-3-small',
--     NULL,
--     'subscription-key',
--     '<endpoint-key>'
-- );

-- Register a custom reranking model.
-- SELECT model_registry.model_add(
--     'reranker-byom',
--     'https://<your-resource-name>.services.ai.azure.com/',
--     '<reranker-deployment-name>',
--     'Cohere-rerank-v4.0-fast',
--     NULL,
--     'subscription-key',
--     '<endpoint-key>'
-- );
```

To use the custom embedding, replace `default-embedding` with `text-embedding-3-small-byom` throughout the remaining alias check, probe, pipeline, and queries, including `embedding_model` in `ai.search`. Do not substitute a chat or reranking alias for an embedding model. The main walkthrough remains configured for managed models.

Whether using managed models or BYOM, confirm that the chosen embedding model is registered and responds:

```sql
SELECT alias, model_name, status
FROM model_registry.model_list_all()
WHERE alias = 'default-embedding';

WITH probe AS (
    SELECT ai.embed(
        text => 'connectivity test',
        model => 'default-embedding',
        dimensions => 1536
    )::vector AS embedding
)
SELECT vector_dims(embedding) AS embedding_dimensions,
       embedding IS NOT NULL AND vector_dims(embedding) = 1536 AS embedding_ready
FROM probe;
```

Require a registered alias, `embedding_dimensions = 1536`, and `embedding_ready = true`. Stop and fix model configuration if the probe fails or returns a NULL embedding.

```sql
CREATE SCHEMA training_ai_lab;
SET search_path = training_ai_lab, public;
```

## Part 2: Load Walmart product data

The sample loads 10 rows from [`data/walmart_products_sample.csv`](data/walmart_products_sample.csv): LED replacement bulbs, two sizes of a Fruit of the Loom tank top, dog collars, phone cases, and reading glasses. The generated `content` combines the product name, brand, category, size, and description. Prices, availability, and URLs stay in the source table and are not embedded.

```sql
CREATE TABLE training_ai_lab.training_catalog (
    id           integer PRIMARY KEY,
    product_name text NOT NULL CHECK (btrim(product_name) <> ''),
    brand        text,
    category     text,
    package_size text,
    list_price   numeric,
    sale_price   numeric,
    available    boolean,
    product_url  text,
    description  text NOT NULL CHECK (btrim(description) <> ''),
    content      text GENERATED ALWAYS AS (
        product_name
        || COALESCE(E'\nBrand: ' || NULLIF(btrim(brand), ''), '')
        || COALESCE(E'\nCategory: ' || NULLIF(btrim(category), ''), '')
        || COALESCE(E'\nSize: ' || NULLIF(btrim(package_size), ''), '')
        || E'\n' || description
    ) STORED
);

INSERT INTO training_ai_lab.training_catalog
    (id, product_name, brand, category, package_size, list_price, sale_price, available, product_url, description)
VALUES
    (13691, 'Replacement for PHILIPS 27229-4 LED REPLACEMENT replacement light bulb lamp', 'CHOSEN SUPPLIES', 'Household Essentials > Light Bulbs > All Light Bulbs', NULL,
     45.95, 45.95, true, 'https://www.walmart.com/ip/Replacement-for-PHILIPS-27229-4-LED-REPLACEMENT-replacement-light-bulb-lamp/321351850',
     'Watts: 18 Bulb Shape: T8 Color: 5000 Manufacturer: CHOSEN SUPPLIES |Replacement for PHILIPS 27229-4 LED REPLACEMENT replacement light bulb lamp'),
    (8449, 'Replacement for ORBITEC T 12 PSB GREEN LED REPLACEMENT replacement light bulb lamp', 'CHOSEN SUPPLIES', 'Household Essentials > Light Bulbs > All Light Bulbs', NULL,
     32.50, 32.50, true, 'https://www.walmart.com/ip/Replacement-for-ORBITEC-T-12-PSB-GREEN-LED-REPLACEMENT-replacement-light-bulb-lamp/420605722',
     'Volts: 12 Bulb Shape: T2 Manufacturer: CHOSEN SUPPLIES |Replacement for ORBITEC T 12 PSB GREEN LED REPLACEMENT replacement light bulb lamp'),
    (2, 'Fruit of the Loom T-Shirts HD Cotton Tank Top', 'Fruit of the Loom', 'Clothing > Men > Mens T-Shirts & Tank Tops > Mens Tank Tops', 'clothing size m',
     5.94, 5.94, true, 'https://www.walmart.com/ip/Fruit-of-the-Loom-T-Shirts-HD-Cotton-Tank-Top/536273209',
     '5.0 oz., 100% pre-shrunk cotton Athletic Heather is 90/10 cotton/polyester Black Heather, Neon Colors and Safety Green are 50/50 cotton/polyester High-density fabric for exceptional print clarity Double-needle neck, armholes, and bottom hem Quarter-turned Tearaway label | 5.0 oz., 100% pre-shrunk cotton Athletic Heather is 90/10 cotton/polyester Black Heather, Neon Colors and Safety Green are 50/50 cotton/polyester'),
    (412, 'Fruit of the Loom T-Shirts HD Cotton Tank Top', 'Fruit of the Loom', 'Clothing > Men > Mens T-Shirts & Tank Tops > Mens Tank Tops', 'clothing size xl',
     5.99, 5.99, true, 'https://www.walmart.com/ip/Fruit-of-the-Loom-T-Shirts-HD-Cotton-Tank-Top/536273209',
     '5.0 oz., 100% pre-shrunk cotton Athletic Heather is 90/10 cotton/polyester Black Heather, Neon Colors and Safety Green are 50/50 cotton/polyester High-density fabric for exceptional print clarity Double-needle neck, armholes, and bottom hem Quarter-turned Tearaway label | 5.0 oz., 100% pre-shrunk cotton Athletic Heather is 90/10 cotton/polyester Black Heather, Neon Colors and Safety Green are 50/50 cotton/polyester'),
    (15288, 'Plain Nylon Dog Collar XS Purple', 'Mirage Pet Products', 'Pets > Dogs > Dog Collars & Leashes', NULL,
     11.98, 11.98, true, 'https://www.walmart.com/ip/Plain-Nylon-Dog-Collar-XS-Purple/184100667',
     'Plain Nylon Dog Collar XS Purple|Made in the USA. High qualtiy webbing made to military standards with heavy duty hardware.'),
    (25872, 'Mirage 625-RD BK10 Crystal and Red Spikes Dog Collar Black - Size 10', '625-RD BK10', 'Pets > Dogs > Dog Collars & Leashes', NULL,
     15.74, 15.74, true, 'https://www.walmart.com/ip/Mirage-625-RD-BK10-Crystal-and-Red-Spikes-Dog-Collar-Black-Size-10/133274357',
     'Mirage 625-RD BK10 Crystal and Red Spikes Dog Collar Black - Size 10|Crystal and Red Spikes Dog Collar Black - 10'),
    (9361, 'Plain Leather Collars Yellow 14', 'n/a', 'Pets > Dogs > Dog Collars & Leashes', NULL,
     15.74, 15.74, true, 'https://www.walmart.com/ip/Plain-Leather-Collars-Yellow-14/137588623',
     'Mirage Pet Products Plain Leather Yellow Dog Collar, 14"|Plain Leather Collars Yellow 14'),
    (11657, 'Shark Vs Narwhal Galaxy S8 Case', 'Custom Cases', 'Cell Phones > Cellphone Accessories > Cases & Protectors > Cell Phone Cases', NULL,
     11.97, 11.97, true, 'https://www.walmart.com/ip/Shark-Vs-Narwhal-Galaxy-S8-Case/542566448',
     'Shark Vs Narwhal designed phone case compatible with Samsung Galaxy S8.|Fits the Samsung Galaxy S8'),
    (6477, 'Basketball Galaxy S7 Edge Case', 'Custom Cases', 'Cell Phones > Cellphone Accessories > Cases & Protectors > Cell Phone Cases', NULL,
     11.97, 11.97, true, 'https://www.walmart.com/ip/Basketball-Galaxy-S7-Edge-Case/516067292',
     'Basketball designed phone case compatible with Samsung Galaxy S7 Edge.|Fits the Samsung Galaxy S7 Edge'),
    (1, 'Ebe Men Black Rectangle Half Rim Spring Hinge Eyewear Reading Glasses 2036', 'Eye Buy Express', 'Health > Home Health Care > Daily Living Aids', 'size 6.25',
     30.99, 30.99, true, 'https://www.walmart.com/ip/Ebe-Men-Black-Rectangle-Half-Rim-Spring-Hinge-Eyewear-Reading-Glasses-2036/199534909',
     'Count on EBE for all of your eye correction needs this light weight sleek looking pair of glasses are something to be won. We guarantee you will love the style of these frames with the sharply colored temples on the side of your face give a great fashion look and a great comfort your face we guarantee your satisfaction.| Always custom made to your individual order specifications in our FDA Listed Lab with the remarkable Optical grade Custom frames and Lenses available. Better style better grade and always less than retail. Rx lens included! Glasses come with a Hard protective case and micro fiber cleaning cloth. Very light and strong frame with Ebe signature comfort fit bridge for easy all day use without hot spots. We design and produce all of our frames and lenses in our FDA listed Labs. Lenses Include Anti-Glare and Anti-Reflective Coating. You will Love your New Glasses and we Guarantee it 100%. We do not sell Cheap "drug store" reading glasses. Lens Width=55, Lens Height=29, Bridge Width=18, Temple Length=140, Frame Width=138');

SELECT count(*) AS source_document_count
FROM training_ai_lab.training_catalog;
```

Require `source_document_count = 10`. The CSV's unique `id` is the required incremental column for this one-time load. It is not a revision watermark for updates. The pipeline reads the generated text, not the URLs.

### Optional: load the full dataset

To try all 5,487 product and variant rows, use a **new lab database** and skip the `INSERT` above. Then load the CSV with `psql`'s client-side `\copy`, which reads the file from your machine. Run it as a single line from the repository root, connected to the same database:

```text
\copy training_ai_lab.training_catalog (id, product_name, brand, category, package_size, list_price, sale_price, available, product_url, description) FROM 'data/walmart_products_sample.csv' WITH (FORMAT csv, HEADER true, ENCODING 'UTF8')
```

Then require `source_document_count = 5487`. The full load makes thousands of embedding calls in Part 3, so it takes longer and costs more than the sample.

## Part 3: Chunk and embed documents in one durable pipeline

Create an empty sink with the exact output names for chunking and embedding. The sample uses a chunk size of 512, overlap of 128, and 1,536-dimensional embeddings. Evaluate chunk boundaries for your own corpus.

To carry source metadata into each chunk row, create sink columns with the same names as the source columns and compatible types. The sink below keeps the product URL, name, description, and both prices. These fields are copied separately; the embedding step still reads only `chunk_text`.

During preview, `ai.chunk_step` emits a **batch-local row number** as `doc_id`, not `training_catalog.id`. It can repeat across batches or incremental runs. This lab submits one run into an empty sink. Do not join chunks to source rows using `doc_id`, treat it as a durable key, or rerun into the populated sink.

```sql
CREATE TABLE training_ai_lab.document_chunks (
    doc_id      INT,
    chunk_index INT,
    chunk_text  TEXT,
    product_url  TEXT,
    product_name TEXT,
    description TEXT,
    list_price TEXT,
    sale_price TEXT,
    embedding   vector(1536)
);

SELECT column_name, data_type, udt_name
FROM information_schema.columns
WHERE table_schema = 'training_ai_lab' AND table_name = 'document_chunks'
ORDER BY ordinal_position;
```

Confirm the sink has the columns shown above (`embedding` has `udt_name = vector`). If the sink does not exist, `ai.create_pipeline` creates it from inferred outputs, without keys, constraints, or indexes. An existing sink missing a step's output column can silently discard that result while reporting success, so inspect the schema before running and validate values afterward. A custom `output` argument on a builder must match the sink and downstream queries. This lab uses default output names.

```sql
SELECT ai.create_pipeline(
    name => 'training_document_retrieval',
    source => ai.table_source(
        table_name => 'training_catalog',
        incremental_column => 'id',
        schema_name => 'training_ai_lab'
    ),
    steps => ARRAY[
        ai.chunk_step(
            input => 'content',
            chunk_size => 512,
            overlap => 128
        ),
        ai.embed_step(
            input => 'chunk_text',
            dimensions => 1536,
            model => 'default-embedding'
        )
    ],
    trigger => 'manual',
    sink => ai.table_sink(
        table_name => 'document_chunks',
        schema_name => 'training_ai_lab'
    )
);

SELECT ai.explain('training_document_retrieval');
SELECT ai.run('training_document_retrieval');
```

Creation registers a definition; it does not process existing rows. `ai.run` submits a durable instance and returns **before completion**. Let the submission commit, then poll:

```sql
SELECT * FROM ai.status('training_document_retrieval');

SELECT id, instance_id, status, rows_processed, error, started_at, completed_at
FROM ai.pipeline_runs
WHERE pipeline_name = 'training_document_retrieval'
ORDER BY id DESC
LIMIT 5;
```

**Stop before Part 4 until `last_run_status = completed` and the latest run has completed.** If it fails or is terminated, inspect `error` and `instance_id`. During preview, `ai.status().total_processed` can remain zero even for a completed run; use `ai.pipeline_runs.rows_processed` for per-run progress. Empty output is never proof of success.

Both `manual` and `on_change` require an incremental column. `on_change` still needs an explicit initial `ai.run`; source deletes do not trigger processing, and changes during an active run do not queue another run. This lab intentionally uses manual execution.

## Part 4: Verify searchable chunks

Inspect actual output only after completion. Require nonempty text, valid embeddings, and non-NULL chunk coordinates before retrieval. `(doc_id, chunk_index)` can repeat across batches:

```sql
SELECT *
FROM training_ai_lab.document_chunks
ORDER BY doc_id, chunk_index
LIMIT 10;

SELECT
    count(*) AS chunk_count,
    count(*) FILTER (WHERE chunk_text IS NULL OR btrim(chunk_text) = '') AS empty_chunks,
    count(*) FILTER (WHERE embedding IS NULL OR vector_dims(embedding) <> 1536) AS invalid_embeddings
FROM training_ai_lab.document_chunks;

SELECT count(*) FILTER (WHERE doc_id IS NULL OR chunk_index IS NULL) AS invalid_chunk_ids
FROM training_ai_lab.document_chunks;
```

Require `chunk_count > 0`, `empty_chunks = 0`, `invalid_embeddings = 0`, and `invalid_chunk_ids = 0`. Use the first query to inspect the chunk text and confirm the copied metadata matches the catalog. A source price that is `NULL` can remain `NULL` in the sink. Chunk count is not source document count.

If validation fails, inspect run history and model configuration. A normal rerun can skip rows already checkpointed. For recovery or model/chunking changes, preserve the current sink, backfill into a separate staging sink, wait for completion, and validate before replacement. Do not truncate the current sink before an asynchronous backfill finishes. See [output verification and safe rebuilds](https://learn.microsoft.com/en-us/azure/horizondb/ai/ai-pipelines#verify-pipeline-output). Incremental selection does not make this append-only sink update-safe or model calls exactly-once.

## Part 5: Add DiskANN and run vector search

Create a cosine-distance index after embeddings exist, then retrieve five semantically similar chunks. Lower cosine distance is better. This catalog sample is for training, not a latency or recall benchmark.

```sql
CREATE INDEX document_chunks_embedding_diskann_idx
    ON training_ai_lab.document_chunks USING diskann (embedding vector_cosine_ops);

SELECT *
FROM training_ai_lab.document_chunks
ORDER BY embedding <=> ai.embed(
    text => 'LED light bulbs',
    model => 'default-embedding',
    dimensions => 1536
)::vector(1536)
LIMIT 5;
```

## Part 6: Add BM25 and run keyword search

BM25 provides keyword retrieval without a query embedding. Order the `<@>` score ascending.

```sql
CREATE INDEX document_chunks_bm25_idx
    ON training_ai_lab.document_chunks USING bm25 (chunk_text)
    WITH (text_config = 'english');

SELECT chunk_text, chunk_text <@> to_bm25query(
        'LED light bulbs', 'training_ai_lab.document_chunks_bm25_idx'
    ) AS bm25_score
FROM training_ai_lab.document_chunks
ORDER BY bm25_score
LIMIT 10;
```

## Part 7: Hybrid ai.search demonstration

The [documented `ai.search` API](https://learn.microsoft.com/en-us/azure/horizondb/ai/ai-search) is a higher-level retrieval interface, not an answer generator. Confirm the installed signature first. If absent or incompatible, skip to Part 8:

```sql
SELECT p.oid::regprocedure AS function_signature,
       pg_get_function_arguments(p.oid) AS arguments
FROM pg_proc AS p
JOIN pg_namespace AS n ON n.oid = p.pronamespace
WHERE n.nspname = 'ai' AND p.proname = 'search';
```

Run the query after verifying availability and both eligible indexes:

```sql
SELECT chunks.doc_id, chunks.chunk_index, chunks.chunk_text,
       result.match_type, result.score
FROM ai.search(
    query => 'LED light bulbs',
    source_table => 'training_ai_lab.document_chunks',
    search_type => 'hybrid',
    top_k => 10,
    content_column => 'chunk_text',
    embedding_column => 'embedding',
    embedding_model => 'default-embedding',
    rerank => false
) AS result
JOIN training_ai_lab.document_chunks AS chunks ON chunks.ctid = result.ctid
ORDER BY result.score DESC;
```

Require no more than ten rows, non-NULL scores, and passages joined to the intended table. Inspect `match_type` and both indexes: hybrid mode can fall back to one retrieval method when the other index is missing. `ctid` is a physical row version used only for this same-statement join, not a persistent identifier. Reranking is disabled, so no reranker registration is needed.

## Part 8: Custom hybrid retrieval with reciprocal rank fusion (optional)

`params` prepares both queries. Each branch ranks up to 50 candidates. Fuse results from either branch using `ctid` within the statement so batch-local chunk IDs cannot conflate different rows. Return the top ten fused scores using constant 60 and fallback rank 1000 for a missing match.

```sql
WITH
params AS (
    SELECT
        to_bm25query(
            'LED light bulbs', 'training_ai_lab.document_chunks_bm25_idx'
        ) AS q_bm25,
        ai.embed(
            text => 'LED light bulbs',
            model => 'default-embedding',
            dimensions => 1536
        )::vector(1536) AS q_vec
),
bm25 AS (
    SELECT
        p.ctid,
        ROW_NUMBER() OVER (ORDER BY p.chunk_text <@> params.q_bm25) AS bm25_rank
    FROM training_ai_lab.document_chunks AS p
    CROSS JOIN params
    ORDER BY p.chunk_text <@> params.q_bm25
    LIMIT 50
),
vec AS (
    SELECT
        p.ctid,
        ROW_NUMBER() OVER (ORDER BY p.embedding <=> params.q_vec) AS vec_rank
    FROM training_ai_lab.document_chunks AS p
    CROSS JOIN params
    ORDER BY p.embedding <=> params.q_vec
    LIMIT 50
)
SELECT
    p.doc_id, p.chunk_index, p.chunk_text,
    (1.0 / (60 + COALESCE(b.bm25_rank, 1000)))
        + (1.0 / (60 + COALESCE(v.vec_rank, 1000))) AS rrf_score
FROM training_ai_lab.document_chunks AS p
LEFT JOIN bm25 AS b
    ON b.ctid = p.ctid
LEFT JOIN vec AS v
    ON v.ctid = p.ctid
WHERE b.ctid IS NOT NULL OR v.ctid IS NOT NULL
ORDER BY rrf_score DESC
LIMIT 10;
```

Change the question consistently in both branches when comparing retrieval behavior. Do not assume the highest-ranked passage is sufficient to generate an answer.

## Preview and lifecycle notes

Pipelines read HorizonDB tables; external content must first land in a staging table. Creation, runs, backfills, and other management operations require the primary endpoint and read-write transactions. Pipeline state is not portable across major `pg_durable` versions during preview; drain or pause running pipelines before upgrading.

The lab intentionally leaves its objects available for inspection. Do not drop the pipeline while a run is active. Use the [documented lifecycle](https://learn.microsoft.com/en-us/azure/horizondb/ai/ai-pipelines#manage-the-pipeline-lifecycle) when finished, removing only objects created for your dedicated lab.
