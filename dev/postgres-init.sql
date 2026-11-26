-- The core's role: owns its databases and is subject to row-level security (ADR 0009).
CREATE ROLE bree LOGIN PASSWORD 'bree' CREATEDB NOSUPERUSER NOBYPASSRLS;
