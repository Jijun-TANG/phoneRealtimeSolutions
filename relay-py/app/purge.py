"""Retention: delete old sessions (rows cascade) and their photos in S3, and old one-time codes.

uv run python -m app.purge                  sessions older than RETENTION_DAYS, and the invite,
                                            reset and app codes that expired more than a day ago
uv run python -m app.purge --session <uuid> one session, now
"""

from __future__ import annotations

import argparse
import asyncio
from uuid import UUID

from . import config, store


async def main() -> None:
    """Delete one session, or everything past its retention, and print how much went."""
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--session", type=UUID, help="delete this session now")
    parser.add_argument("--days", type=int, default=config.RETENTION_DAYS)
    args = parser.parse_args()
    await store.start()
    try:
        targets = [args.session] if args.session else await store.retention.sessions_older_than(args.days)
        for session_id in targets:
            await store.retention.delete_session(session_id)
        print(f"deleted {len(targets)} session(s)")
        if not args.session:
            print(f"deleted {await store.retention.delete_expired_codes()} expired code(s)")
    finally:
        await store.stop()


if __name__ == "__main__":
    asyncio.run(main())
