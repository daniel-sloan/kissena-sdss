# Convert SDA ({"Table": [...]}) or Census API ([[...]]) JSON to CSV; first row = header
import json, csv, sys
d = json.load(open(sys.argv[1]))
rows = d["Table"] if isinstance(d, dict) else d
with open(sys.argv[2], "w", newline="") as f:
    csv.writer(f).writerows(rows)
