-- Signing in through a Supabase project (the OAuth2 server): its user id is one more kind of identity.
alter table identities drop constraint identities_provider_check;
alter table identities add constraint identities_provider_check check (provider in ('apple', 'google', 'supabase'));
