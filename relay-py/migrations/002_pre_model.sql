-- The whole relay path before the model call, from the moment a request's headers arrive.
-- overhead_ms starts later (once the upload is parsed) and keeps its meaning for stored history.
-- Microseconds, because the Rust relay needs the resolution. Not on the wire.
alter table asks add column pre_model_us int;
