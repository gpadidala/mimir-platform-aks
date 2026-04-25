#!/usr/bin/env python3
"""Capacity sizing calculator for a Mimir microservices deployment.

Usage:
  scripts/capacity-calc.py --series 5_000_000 --samples-s 500_000 --rf 3

Prints recommended floor replicas for distributors, ingesters, queriers,
store-gateways, memcached pool sizing, and WAL/block PV sizing.
"""
from __future__ import annotations

import argparse
import math


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--series", type=int, default=5_000_000,
                   help="Global active series target")
    p.add_argument("--samples-s", type=int, default=500_000,
                   help="Global samples/s ingest rate")
    p.add_argument("--rf", type=int, default=3, help="Replication factor")
    p.add_argument("--retention-days", type=int, default=390,
                   help="Block retention (days)")
    p.add_argument("--dist-per-samples-s", type=int, default=40_000,
                   help="samples/s per distributor replica")
    p.add_argument("--ing-per-series", type=int, default=200_000,
                   help="active series per ingester replica")
    p.add_argument("--sg-per-blocks", type=int, default=1500,
                   help="blocks/replica cap for store-gateway")
    args = p.parse_args()

    # Distributor floor
    dist = max(12, math.ceil(args.samples_s / args.dist_per_samples_s))

    # Ingester floor (series are RF-replicated)
    ing = max(30, math.ceil(args.series * args.rf / args.ing_per_series))

    # Querier floor — rough: 1 per 40k samples/s of ingest, plus 1 per 500k
    # series of bucket-store fan-out.
    qr = max(12, math.ceil(args.samples_s / 40_000 + args.series / 500_000))

    # Store-gateway floor — blocks = days * (~6 blocks/day after compaction)
    est_blocks = args.retention_days * 6
    sg = max(9, math.ceil(est_blocks / args.sg_per_blocks))

    # Chunks memcached: 5 min of hot samples at 16 bytes each (approx).
    hot_samples = args.samples_s * 300
    chunks_pool_mib = math.ceil(hot_samples * 16 / (1024 ** 2))

    # WAL/head-block PV: 2h of samples at ~8 bytes compressed.
    wal_gib = max(30, math.ceil(args.samples_s * 7200 * 8 / (1024 ** 3)))

    # Blocks storage
    # ~1.4 bytes/sample on disk (zstd), * seconds/day * days
    bytes_per_day = args.samples_s * 86400 * 1.4
    total_tib = bytes_per_day * args.retention_days / (1024 ** 4)

    print("=" * 64)
    print(f"Capacity plan:  {args.series:,} series, {args.samples_s:,} samples/s, RF={args.rf}")
    print("=" * 64)
    print(f"Volume / day              : {bytes_per_day / (1024**4):,.2f} TiB")
    print(f"Total footprint ({args.retention_days} d)  : {total_tib:,.1f} TiB")
    print("-" * 64)
    print(f"Distributor floor         : {dist} replicas  (@ {args.dist_per_samples_s:,} samples/s each)")
    print(f"Ingester floor            : {ing} replicas   (@ {args.ing_per_series:,} series each, RF={args.rf})")
    print(f"Querier floor             : {qr} replicas")
    print(f"Store-gateway floor       : {sg} replicas   (~{est_blocks} blocks total)")
    print(f"Chunks memcached pool     : {chunks_pool_mib:,} MiB (5 min hot)")
    print(f"WAL / head PV per ingester: {wal_gib} GiB")
    print()


if __name__ == "__main__":
    main()
