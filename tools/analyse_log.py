"""Summarise fasttrackd sessions from a file or pasted issue text as JSON lines."""
import datetime
import fileinput
import json
import math
import re

USB = re.compile(r'EP3/EP4 completions (\d+)/(\d+), out/in packet errors (\d+)/(\d+), submit errors (\d+)')
STATS = re.compile(r'out underruns (\d+) \((\d+) frames\), min out margin ([-.\d]+) ms, '
                   r'in underruns (\d+) \(in lag max ([.\d]+) ms\), xruns (\d+), clock jitter max ([.\d]+)')


def distribution(values):
    if not values:
        return None
    v = sorted(values)
    return [v[0], v[math.ceil(.5*len(v))-1], v[math.ceil(.99*len(v))-1], v[-1]]


def summary(start, rate, rows, usb, events):
    result = dict(start=str(start), hz=rate, reports=len(rows), events=events)
    for name, group in [('all', rows), ('after_first_report', rows[1:])]:
        if group:
            result[name] = dict(out=sum(x[1] for x in group), missing=sum(x[2] for x in group),
                                margin_ms=distribution([x[3] for x in group]),
                                in_underruns=sum(x[4] for x in group),
                                max_lag_ms=max(x[5] for x in group), xruns=sum(x[6] for x in group),
                                jitter_ms=distribution([x[7] for x in group]))
    if rows:
        result['through'] = str(rows[-1][0])
        result['gaps_s'] = [gap for a,b in zip(rows, rows[1:])
                            if (gap := (b[0]-a[0]).total_seconds()) > 6 or gap < 0]
    if usb:
        result['last_counts'] = usb[-1][1:]
        if rate <= 48000:
            result["max_skew"] = max(abs(x[1]-x[2]) for x in usb)
        result['errors'] = []
        prev = (start,0,0,0,0,0)
        for row in usb:
            if row[3:] != prev[3:]:
                result['errors'].append([str(row[0]), *[a-b for a,b in zip(row[3:], prev[3:])]])
            prev = row
        if len(usb) > 1:
            seconds = (usb[-1][0]-usb[0][0]).total_seconds()
            if seconds > 0:
                result['completions_s'] = [round((usb[-1][i]-usb[0][i])/seconds,2) for i in (1,2)]
    return result


def sessions(lines):
    start = None
    for line in lines:
        match = re.search(r'(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) fasttrackd: (.*)', line)
        if not match:
            continue
        time = datetime.datetime.fromisoformat(match[1])
        msg = match[2].strip('` ')
        change = re.match(r'streaming at (\d+) Hz', msg)
        if start and (change or msg.startswith(('started (','stopped','shutting down'))):
            yield summary(start, rate, rows, usb, events)
            start = None
        if change:
            start, rate = time, int(change[1])
            rows, usb, events = [], [], []
        elif start:
            if (m := USB.search(msg)):
                usb.append((time, *map(int, m.groups())))
            elif (m := STATS.search(msg)):
                rows.append((time, *map(float, m.groups())))
            elif msg.startswith(('recovering','xrun:', 'device disconnected','EP ', 'SET_CUR')):
                events.append([str(time), msg])
    if start:
        yield summary(start, rate, rows, usb, events)


if __name__ == '__main__':
    for session in sessions(fileinput.input()):
        print(json.dumps(session))
