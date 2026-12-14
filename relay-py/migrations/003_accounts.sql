-- Accounts: email + password, Apple / Google identities, passkeys, one-time codes.
-- A user made by app.pair keeps working: no email, no way to sign in, only its pairing token.
-- An account's users.name is 'acct-<first 8 hex of its id>' (unique, and it is what the relays
-- log), never its email. The human name is display_name.
alter table users add column email text, add column display_name text, add column password_hash text;
create unique index users_email_key on users (email) where email is not null;   -- stored lower-cased

create table identities (                       -- Apple / Google identities of a user
  provider   text not null check (provider in ('apple', 'google')),
  subject    text not null,                     -- the provider's stable user id ("sub")
  user_id    uuid not null references users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (provider, subject),
  unique (user_id, provider)
);

create table passkeys (
  credential_id text primary key,               -- base64url, as the browser reports it
  user_id      uuid not null references users(id) on delete cascade,
  rp_id        text not null,                   -- the host it was made for: 'localhost' or the HTTPS host
  public_key   bytea not null,                  -- SubjectPublicKeyInfo, DER
  alg          int not null check (alg in (-7, -257)),   -- ES256, RS256
  sign_count   bigint not null default 0,
  name         text not null,
  created_at   timestamptz not null default now(),
  last_used_at timestamptz
);
create index passkeys_user on passkeys (user_id);

create table auth_codes (                       -- one-time codes, stored hashed
  code_hash  text primary key,                  -- sha256 hex of the normalised code
  kind       text not null check (kind in ('invite', 'reset', 'app')),
  email      text,                              -- reset: the account. invite: optional binding
  user_id    uuid references users(id) on delete cascade,   -- app: whose sign-in the code carries
  challenge  text,                              -- app: PKCE S256 challenge, null for a QR code
  expires_at timestamptz not null,
  used_at    timestamptz,
  created_at timestamptz not null default now()
);
