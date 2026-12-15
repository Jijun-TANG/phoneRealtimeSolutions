"""Signing in, without SQL and without FastAPI, one module per subject. routes/accounts/ makes routes of it.

Callers name the subject: `signin.passwords.hash_password(...)`. What a module remembers (counted
guesses, spent challenges, key sets) is in memory and belongs to that module alone.

Nothing here logs what passes through: emails, passwords, codes, nonces and ID tokens stay out
of the logs.
"""

from . import challenges, codes, id_tokens, passkeys, passwords, supabase, throttle, validation

__all__ = ["challenges", "codes", "id_tokens", "passkeys", "passwords", "supabase", "throttle", "validation"]
