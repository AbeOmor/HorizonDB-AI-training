-- Azure HorizonDB document retrieval training: Walmart product catalog.
-- Execute section by section on the primary with autocommit enabled.
-- Stop on errors; do not execute the entire script as one transaction.
-- Setup is run-once. Wait for Part 3 completion before continuing.
-- Reference: https://learn.microsoft.com/en-us/azure/horizondb/ai/ai-pipelines

---====================================================
-- ## Part 1: Verify prerequisites and the embedding model
---====================================================
-- Allowlist extensions and preload pg_durable and pg_textsearch first.
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pg_diskann;
CREATE EXTENSION IF NOT EXISTS pg_textsearch;
CREATE EXTENSION IF NOT EXISTS pg_durable;
CREATE EXTENSION IF NOT EXISTS azure_ai;

SELECT extname, extversion
FROM pg_extension
WHERE extname IN ('vector', 'pg_diskann', 'pg_textsearch', 'pg_durable', 'azure_ai')
ORDER BY extname;

-- STOP if azure_ai is older than 2.5.6. See the lab's upgrade instructions.
SELECT name, version, installed
FROM pg_available_extension_versions
WHERE name = 'azure_ai'
ORDER BY version;

---====================================================
-- ## Part 1B: Register custom models in AIMM (Optional)
---====================================================
-- Skip this section for managed models. Uncomment only the registrations needed
-- in your approved local tooling; replace placeholders there, never in Git.
-- Chat and reranking models are optional extensions, not required for this lab.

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

-- For BYOM, replace default-embedding with text-embedding-3-small-byom in the
-- alias check, probe, pipeline, and queries (embedding_model in ai.search).
-- Registration does not validate connectivity; require a successful probe.
SELECT alias, model_name, status
FROM model_registry.model_list_all()
WHERE alias = 'default-embedding';

-- Require embedding_dimensions = 1536 and embedding_ready = true.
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

CREATE SCHEMA training_ai_lab;
SET search_path = training_ai_lab, public;

---====================================================
-- ## Part 2: Load Walmart product data
---====================================================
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

-- Ten sample rows from data/walmart_products_sample.csv. See the lab guide to load the full file.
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

-- Require source_document_count = 10.
SELECT count(*) AS source_document_count
FROM training_ai_lab.training_catalog;

---====================================================
-- ## Part 3: Chunk and embed documents in one durable pipeline
---====================================================
-- Run once into this empty sink. doc_id is batch-local, not training_catalog.id.
-- Tip: Use matching column names in the sink to carry source fields into each
-- chunk row. The product and price fields below are copied from training_catalog.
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
-- SELECT ai.drop_pipeline('training_document_retrieval');

-- STOP HERE: ai.run submits asynchronously; let it commit before polling.
-- Require last_run_status = 'completed'. On failed/terminated, inspect error.
SELECT * FROM ai.status('training_document_retrieval');

SELECT id, instance_id, status, rows_processed, error, started_at, completed_at
FROM ai.pipeline_runs
WHERE pipeline_name = 'training_document_retrieval'
ORDER BY id DESC
LIMIT 5;

---====================================================
-- ## Part 4: Verify searchable chunks
---====================================================
-- After the run completes, check chunk text, embeddings, and copied source values.
SELECT *
FROM training_ai_lab.document_chunks
ORDER BY doc_id, chunk_index
LIMIT 10;

---====================================================
-- ## Part 5: Add DiskANN and run vector search
---====================================================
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

---====================================================
-- ## Part 6: Add BM25 and run keyword search
---====================================================
CREATE INDEX document_chunks_bm25_idx
    ON training_ai_lab.document_chunks USING bm25 (chunk_text)
    WITH (text_config = 'english');

SELECT chunk_text, chunk_text <@> to_bm25query(
        'LED light bulbs', 'training_ai_lab.document_chunks_bm25_idx'
    ) AS bm25_score
FROM training_ai_lab.document_chunks
ORDER BY bm25_score
LIMIT 10;

--====================================================
-- ## Part 7: Hybrid ai.search demonstration
---====================================================
-- Use the lab guide's signature check before running this example.
SELECT chunks.doc_id, chunks.product_name, chunks.list_price, chunks.chunk_index, chunks.chunk_text, 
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

---====================================================
-- ## Part 8 (Optional): Custom Hybrid retrieval with reciprocal rank fusion
---====================================================
-- Use ctid only within this statement; batch-local chunk IDs can repeat.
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