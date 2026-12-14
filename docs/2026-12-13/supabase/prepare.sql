-- AskRelay in a Supabase project: a role of its own and a schema that the Data API does not show. Once per project, as
-- the role postgres: paste it into the SQL editor. Put a password in the place of :'password', in single quotes: 32 or
-- more letters and digits (openssl rand -hex 24), nothing else, because it goes into a URL. Left as it is, nothing runs.
-- With psql: psql "<address of postgres>" -1 -v ON_ERROR_STOP=1 -v password=... -f docs/2026-12-13/supabase/prepare.sql
create extension if not exists vector schema extensions;
create role askrelay login password :'password';
grant usage on schema extensions to askrelay;                   -- without it: type "vector" does not exist
grant askrelay to postgres;                                     -- so that postgres may make the next line
create schema askrelay authorization askrelay;                  -- not public: that one is served to the internet
alter role askrelay set search_path = askrelay, extensions;
alter role askrelay set statement_timeout = '5s';               -- what both relays ask for; a pooler may drop their wish
