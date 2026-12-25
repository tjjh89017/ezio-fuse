#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Make the JSON result and the Markdown summary of one benchmark job.

report.py FACTS RUNS JSON SUMMARY

FACTS has lines of KEY, TYPE (s string, n number, j JSON) and VALUE, separated
by tabs; dots in KEY make nested objects. RUNS is the CSV of bench.sh.

Layout of the JSON. A change that breaks a reader increases "schema"; a new key
does not. 1 MB is 10^6 bytes, and a value that was not measured is null.

  schema        2. In schema 1 transfer_s of EZIO, qBittorrent and every seed
                run had the start of a helper process in it, stop_s of EZIO
                too, client_cpu_s of libtorrent had the start of the client,
                and transfer_s of libtorrent had no parse of the torrent.
                libtorrent and qBittorrent added the torrent paused, so their
                transfer_s had up to 1 s before the session started it. Do not
                compare these values and the ratios between the schemas.
  mode          "full" or "quick"
  reliable      false for a quick run: one run of a small image shows no speed
  complete      false when the job stopped before its last run
  failed_runs   number of entries of "runs" whose check is not "ok"
  failures      a list with the text of every failed check of the job
  repetitions   runs of each setup in each test
  source        commit, ref, event, run_id, run_attempt, started (UTC)
  job           arch, storage ("tmpfs" or "disk": where the side under test
                has its data), kind ("small" or "large" extents), tests
  platform      kernel, os, cpu_model, cpus, memory_mib, cpus_peer (CPUs of the
                other end), cpus_test (CPUs of the side under test), disk
  data          bytes, extents and image_mib of the torrent
  versions      ezio_fuse, ezio (commit), ezio_libtorrent, libtorrent_2_0,
                libtorrent_2_1, qbittorrent
  setups        for each setup NAME:
                  client    "ezio", "libtorrent-2.0", "libtorrent-2.1" or
                            "qbittorrent"
                  storage   "device", "ezio-fuse" or "directory" (plain ext4)
                  runs_in   "host" or "container"
                  version   version of the client
                  settings  the effective settings of the client. qBittorrent
                            has refresh_interval (ms) and finish_resolution_s:
                            its finish is late by up to about this time, and
                            by about 0.15 s on average with 250 ms
                  plugins   the plugins of the libtorrent session; null for
                            EZIO and qBittorrent, which do not show them
                  environment  os and, for client.py, python: the system that
                            the client sees, on the host or in the container
                  container image_id and the options of docker run that change
                            how the client runs; null on the host
  results       a list with one entry for each metric and setup:
                  metric    "restore"       add of the torrent to 100 %
                            "restore_sync"  the same, plus the stop of the
                                            client and the sync of the device
                            "seed"          add on the leecher to 100 %
                  setup
                  runs      number of runs in the median; a run whose check is
                            not "ok" is not in it
                  failed    number of these other runs
                  median_mb_s, min_mb_s, max_mb_s (null without a good run)
                  ratio     median_mb_s divided by that of the setup "ezio"
  runs          a list of every single run in the order of the job, which is
                the same in every job of a test with the same setups:
                  test ("restore" or "seed"), setup, repetition, bytes
                  transfer_s  from directly before the request that adds the
                              torrent to the downloading client (it parses the
                              torrent in it) to a poll that shows 100 %
                  stop_s      from there to the end of the client process, with
                              the write of its queue; restore only
                  sync_s      from there to durable data; restore only. Only
                              the sum with stop_s is comparable between setups
                  parse_s     the part of transfer_s that libtorrent needs to
                              parse the torrent; null when not measured
                  mb_s, sync_mb_s (null for seed)
                  client_cpu_s  from the start to the end of transfer_s
                  fuse_cpu_s, peer_cpu_s  the same for seed; for restore from
                              directly before the start of the client process
                  client_peak_kib, fuse_peak_kib, peer_peak_kib
                            (peak RSS, with the mapped pages of files)
                  mapped    true when the client had a file of the torrent
                            mapped at 100 %; null when not checked
                  check     "ok" when the target equals the source
  fuse_requests for each "TEST/SETUP" of one run with --debug that is not
                timed: READ and WRITE with requests, bytes, common_sizes
                (size: count), peak_in_flight, peak_in_flight_one_inode
"""
import csv
import json
import statistics
import sys

METRICS = {'restore': 'Restore, transfer only', 'restore_sync': 'Restore with stop and sync',
           'seed': 'Seed'}


def read_facts(path):
    out = {}
    with open(path) as f:
        for line in f:
            key, kind, value = line.rstrip('\n').split('\t', 2)
            value = {'s': str, 'n': float, 'j': json.loads}[kind](value)
            if kind == 'n' and value == int(value):
                value = int(value)
            *parents, last = key.split('.')
            node = out
            for p in parents:
                node = node.setdefault(p, {})
            node[last] = value
    return out


def read_runs(path):
    def number(text, convert=float):
        return convert(text) if text else None

    runs = []
    with open(path) as f:
        for r in csv.DictReader(f):
            size, transfer = int(r['bytes']), float(r['transfer_s'])
            stop, sync = number(r['stop_s']), number(r['sync_s'])
            durable = None if sync is None else size / (transfer + stop + sync) / 1e6
            runs.append({
                'test': r['test'], 'setup': r['setup'], 'repetition': int(r['repetition']),
                'bytes': size, 'transfer_s': transfer, 'stop_s': stop, 'sync_s': sync,
                'mb_s': round(size / transfer / 1e6, 2),
                'sync_mb_s': None if durable is None else round(durable, 2),
                'client_cpu_s': number(r['client_cpu_s']), 'fuse_cpu_s': number(r['fuse_cpu_s']),
                'peer_cpu_s': number(r['peer_cpu_s']),
                'client_peak_kib': number(r['client_peak_kib'], int),
                'fuse_peak_kib': number(r['fuse_peak_kib'], int),
                'peer_peak_kib': number(r['peer_peak_kib'], int),
                'mapped': {'yes': True, 'no': False}.get(r['mapped']), 'check': r['check'],
                'parse_s': number(r['parse_s'])})
    return runs


def make_results(runs, setups):
    out = []
    for metric in METRICS:
        test, field = ('restore', 'sync_mb_s') if metric == 'restore_sync' else (metric, 'mb_s')
        speeds = {s: [r[field] for r in runs if r['test'] == test and r['setup'] == s
                      and r['check'] == 'ok'] for s in setups}
        base = statistics.median(speeds['ezio']) if speeds.get('ezio') else None
        for setup, v in speeds.items():
            failed = sum(r['test'] == test and r['setup'] == setup and r['check'] != 'ok' for r in runs)
            if v or failed:
                median = statistics.median(v) if v else None
                out.append({'metric': metric, 'setup': setup, 'runs': len(v), 'failed': failed,
                            'median_mb_s': median, 'min_mb_s': min(v, default=None),
                            'max_mb_s': max(v, default=None),
                            'ratio': round(median / base, 4) if v and base else None})
    return out


def table(head, rows):
    return ['| ' + ' | '.join(head) + ' |', '|' + ' --- |' * len(head)] + [
        '| ' + ' | '.join(str(c) for c in r) + ' |' for r in rows] + ['']


def queue(settings):
    n = settings.get('max_queued_disk_bytes')
    return '-' if n is None else '%g MiB' % (n / 1048576)


def cell(value, form):
    return '-' if value is None else form % value


def summary(d):
    job, out = d['job'], []
    out += ['### Benchmark: %s, %s, %s extents (%s run)' % (
        job['arch'], job['storage'], job['kind'], d['mode']), '']
    if d['failures'] or d['failed_runs']:
        out += ['**FAILED: %d check(s). %d run(s) wrote wrong data and are not in the medians and '
                'ratios.**' % (len(d['failures']), d['failed_runs']), '']
        out += ['- ' + text for text in d['failures']] + ['']
    if not d['reliable']:
        out += ['**The numbers of a quick run are not reliable.** One run of a small image shows '
                'that the benchmark works, and at most a very large regression.', '']
    if not d['complete']:
        out += ['**The job stopped before its last run. The results are not complete.**', '']
    out += ['MB/s, 1 MB = 10^6 bytes. The ratio is to native EZIO of this job. '
            'Do not compare MB/s of two jobs: their machines can differ. Ratios are comparable '
            'only inside one job, not between runs or machine types. At 100 % a client can '
            'still have its write queue in memory; "with stop and sync" includes the write of it. '
            'The sum of stop and sync is comparable between setups, but not one of them alone: '
            'the flush of the data falls in a different part for each client.', '']
    for metric, title in METRICS.items():
        rows = [r for r in d['results'] if r['metric'] == metric]
        if rows:
            out += ['#### ' + title, ''] + table(
                ['Setup', 'Median MB/s', 'Min', 'Max', 'Ratio to EZIO', 'Runs'],
                [[r['setup'], cell(r['median_mb_s'], '%.0f'), cell(r['min_mb_s'], '%.0f'),
                  cell(r['max_mb_s'], '%.0f'), cell(r['ratio'], '%.2f'),
                  '%d%s' % (r['runs'], ' (%d failed)' % r['failed'] if r['failed'] else '')]
                 for r in rows])
    out += ['#### Setups', ''] + table(
        ['Setup', 'Client', 'Storage', 'Client runs in', 'max_queued_disk_bytes'],
        [[name, '%s (%s)' % (s['client'], s.get('version', '-')), s['storage'], s['runs_in'],
          queue(s.get('settings', {}))] for name, s in d['setups'].items()])

    def median(runs, key, scale=1):
        v = [r[key] for r in runs if r[key] is not None and r['check'] == 'ok']
        return '%.1f' % (statistics.median(v) / scale) if v else '-'

    out += ['<details><summary>Time, CPU and memory (medians)</summary>', '']
    rows = []
    for test in ('restore', 'seed'):
        for setup in d['setups']:
            rs = [r for r in d['runs'] if r['test'] == test and r['setup'] == setup]
            if rs:
                rows.append([test, setup, median(rs, 'transfer_s'), median(rs, 'stop_s'),
                             median(rs, 'sync_s'), median(rs, 'client_cpu_s'), median(rs, 'fuse_cpu_s'),
                             median(rs, 'peer_cpu_s'), median(rs, 'client_peak_kib', 1024),
                             median(rs, 'fuse_peak_kib', 1024),
                             ', '.join(sorted({r['check'] for r in rs}))])
    out += table(['Test', 'Setup', 'Transfer s', 'Stop s', 'Sync s', 'Client CPU s', 'ezio-fuse CPU s',
                  'Other end CPU s', 'Client peak MiB', 'ezio-fuse peak MiB', 'Check'], rows)
    out += ['</details>', '']
    if d['fuse_requests']:
        out += ['<details><summary>FUSE requests (one run with --debug, not timed)</summary>', '']
        out += table(
            ['Run', 'Request', 'Count', 'Mean KiB', 'Total / data', 'Peak in flight', 'Peak on one file'],
            [[run, op, q['requests'], '%.1f' % (q['bytes'] / q['requests'] / 1024),
              '%.1f' % (q['bytes'] / d['data']['bytes']), q['peak_in_flight'],
              q['peak_in_flight_one_inode']]
             for run, ops in d['fuse_requests'].items() for op, q in ops.items()])
        out += ['</details>', '']
    about = {k: d[k] for k in ('source', 'platform', 'data', 'versions')}
    about['setups'] = d['setups']
    out += ['<details><summary>Machine, data, versions and setups</summary>', '', '```json',
            json.dumps(about, indent=2), '```', '</details>', '']
    return '\n'.join(out)


def main():
    facts, runs_csv, json_out, summary_out = sys.argv[1:5]
    f, runs = read_facts(facts), read_runs(runs_csv)
    setups = {}
    for name, s in f['setups'].items():
        status = s.pop('status', None)
        if status:
            s.update({k: status[k] for k in ('version', 'settings', 'plugins', 'environment')
                      if k in status})
        s.setdefault('plugins')
        s.setdefault('container')
        setups[name] = s
    d = {'schema': 2, 'mode': f['mode'], 'reliable': f['mode'] == 'full',
         'complete': bool(f.get('complete')),
         'failed_runs': sum(r['check'] != 'ok' for r in runs), 'failures': f.get('failures', []),
         'repetitions': f['repetitions'],
         'source': f['source'], 'job': f['job'], 'platform': f['platform'], 'data': f['data'],
         'versions': f['versions'], 'setups': setups, 'results': make_results(runs, setups),
         'runs': runs, 'fuse_requests': f.get('fuse_requests', {})}
    with open(json_out, 'w') as out:
        json.dump(d, out, indent=2)
        out.write('\n')
    with open(summary_out, 'w') as out:
        out.write(summary(d))


if __name__ == '__main__':
    main()
