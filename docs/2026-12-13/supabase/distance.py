"""How far is a Supabase region from here? Times TCP connects to the public hosts of its pooler: one connect is one round trip.

No login and no project: nothing is sent. From the repository root, on the network the relay will use:

    python3 docs/2026-12-13/supabase/distance.py eu-west-3 eu-central-1

What to do with the number: `done` comes about 6 of these later than with a database on this Mac, a page of the history
2 or 3. The answer of the Rust relay waits for none of them.
"""

import socket
import statistics
import sys
import time

EUROPE = ["eu-west-1", "eu-west-2", "eu-west-3", "eu-central-1", "eu-central-2", "eu-north-1"]


def connect_ms(address: str) -> float:
    """Time one TCP handshake with port 5432.

    Args:
        address (str): An IPv4 address: the name is looked up before, so that this is not timed.

    Returns:
        float: Milliseconds.

    Raises:
        OSError: Nobody answers within 5 s.
    """
    start = time.perf_counter()
    socket.create_connection((address, 5432), 5).close()
    return (time.perf_counter() - start) * 1000


for region in sys.argv[1:] or EUROPE:
    try:
        address = socket.gethostbyname(f"aws-0-{region}.pooler.supabase.com")
        took = [connect_ms(address) for _ in range(15)]
        print(f"{region:15} min {min(took):6.1f}   median {statistics.median(took):6.1f}   max {max(took):6.1f} ms")
    except OSError as problem:
        print(f"{region:15} {problem}")
