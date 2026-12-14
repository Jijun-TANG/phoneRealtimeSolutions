-- One line per table and view of AskRelay: its rows, and a checksum of all of them. The same lines from two databases
-- mean that they hold the same data. move.sh runs it on both sides. It only reads.
set timezone = 'UTC'; set datestyle = 'ISO'; set intervalstyle = 'postgres'; set extra_float_digits = 1;
set statement_timeout = 0;
select format('select %L, count(*), md5(string_agg(h, '''' order by h collate "C")) from (select md5(t::text) as h from %I t) x',
              relname, relname)
from pg_class
where relnamespace = current_schema()::regnamespace and relkind in ('r', 'v') and relname <> 'schema_migrations'
order by relname
\gexec
select 'schema_migrations', count(*), string_agg(filename, ' ' order by filename) from schema_migrations;
