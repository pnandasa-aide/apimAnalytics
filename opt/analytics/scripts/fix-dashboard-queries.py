#!/usr/bin/env python3
"""Fix LogQL queries in dashboard JSON files for Loki 2.9.2 compatibility.

Loki 2.9.2 query rules:
- rate(log-range) works directly — DO NOT wrap in count_over_time
- Aggregation by() must come BEFORE count_over_time(), not after
  e.g. sum by (method) (count_over_time(...)) ✓
  e.g. count_over_time(...) by (method) ✗
"""

import json
import sys

# Old → New query transforms for API Operations
API_OPS_TRANSFORMS = {
    # rate(count_over_time(...)) by (X) → rate(...) by (X)
    'rate(count_over_time({app=~"apim-gateway|apim-access-api|apim-tomcat"}[$__rate_interval]))': 
    'rate({app=~"apim-gateway|apim-access-api|apim-tomcat"}[$__rate_interval])',
    
    'rate(count_over_time({app="apim-gateway"}[$__rate_interval]))':
    'rate({app="apim-gateway"}[$__rate_interval])',
    
    'rate(count_over_time({app="apim-gateway", status=~"5[0-9][0-9]"}[$__rate_interval]))':
    'rate({app="apim-gateway", status=~"5[0-9][0-9]"}[$__rate_interval])',
    
    # Fix grouping: sum(...) by (uri) → sum by (uri) (...)
    'sum(count_over_time({app="apim-gateway"} | pattern `<remote_addr> - <remote_user> [<time_local>] "<method> <uri> <protocol>" <status> <body_bytes_sent> <upstream_time> <request_time> "<http_referer>" "<trace_id>"` [$__range]) by (uri))':
    'sum by (uri) (count_over_time({app="apim-gateway"} | pattern `<remote_addr> - <remote_user> [<time_local>] "<method> <uri> <protocol>" <status> <body_bytes_sent> <upstream_time> <request_time> "<http_referer>" "<trace_id>"` [$__range]))',
}

# Old → New query transforms for Business Analytics
BIZ_TRANSFORMS = {
    # Fix grouping: count_over_time(...) by (method) → sum by (method) (count_over_time(...))
    'sum(count_over_time({app="apim-gateway"}[$__range]) by (method))':
    'sum by (method) (count_over_time({app="apim-gateway"}[$__range]))',
    
    'sum(count_over_time({app="apim-gateway"}[$__range]) by (status))':
    'sum by (status) (count_over_time({app="apim-gateway"}[$__range]))',
    
    'count(count_over_time({app="apim-gateway"}[$__range]) by (method))':
    'count(count by (method) (count_over_time({app="apim-gateway"}[$__range])))',
    
    'sum(count_over_time({app="apim-gateway"} | pattern `<remote_addr> - <remote_user> [<time_local>] "<method> <uri> <protocol>" <status> <body_bytes_sent> <upstream_time> <request_time> "<http_referer>" "<trace_id>"` [$__range]) by (uri))':
    'sum by (uri) (count_over_time({app="apim-gateway"} | pattern `<remote_addr> - <remote_user> [<time_local>] "<method> <uri> <protocol>" <status> <body_bytes_sent> <upstream_time> <request_time> "<http_referer>" "<trace_id>"` [$__range]))',
}


def fix_json_file(filepath, transforms):
    """Fix queries in a JSON dashboard file by walking the JSON tree."""
    with open(filepath) as f:
        data = json.load(f)
    
    # Handle both {"dashboard": {...}} and plain {...} formats
    dash = data.get('dashboard', data)
    
    fixed_count = 0
    total_exprs = 0
    
    def walk_panels(panels):
        nonlocal fixed_count, total_exprs
        for panel in panels:
            # Check targets on this panel
            for t in panel.get('targets', []):
                expr = t.get('expr', '')
                if expr:
                    total_exprs += 1
                    old_expr = expr
                    for old_text, new_text in transforms.items():
                        if old_text in expr:
                            expr = expr.replace(old_text, new_text)
                    if expr != old_expr:
                        t['expr'] = expr
                        fixed_count += 1
                        title = panel.get('title', '?')
                        print(f"  ✓ Panel \"{title}\": fixed")
            # Recurse into sub-panels (row panels)
            walk_panels(panel.get('panels', []))
    
    walk_panels(dash.get('panels', []))
    
    if fixed_count == 0:
        print("  No fixes applied.")
    else:
        # Write back
        with open(filepath, 'w') as f:
            json.dump(data, f, indent=2)
        print(f"  Fixed {fixed_count}/{total_exprs} expressions.")
    
    return fixed_count


def verify_queries(filepath):
    """Verify fixed queries have no remaining invalid patterns."""
    with open(filepath) as f:
        data = json.load(f)
    dash = data.get('dashboard', data)
    
    issues = []
    valid_count = 0
    
    def walk_panels(panels):
        nonlocal valid_count
        for panel in panels:
            for t in panel.get('targets', []):
                expr = t.get('expr', '')
                if not expr:
                    continue
                if 'app=' in expr or 'count_over_time' in expr or 'rate(' in expr:
                    title = panel.get('title', '?')
                    if 'rate(count_over_time' in expr:
                        issues.append(f"  ✗ \"{title}\": still has rate(count_over_time(...))")
                    elif 'count_over_time' in expr and ') by (' in expr:
                        issues.append(f"  ✗ \"{title}\": count_over_time has by() after, not before")
                    else:
                        valid_count += 1
            walk_panels(panel.get('panels', []))
    
    walk_panels(dash.get('panels', []))
    
    print(f"  Valid: {valid_count}, Issues: {len(issues)}")
    for issue in issues:
        print(issue)
    return len(issues) == 0


if __name__ == '__main__':
    base = '/home/ubuntu/_newAnalytic/opt/analytics/dashboards'
    
    for name, transforms in [
        ('api-operations.json', API_OPS_TRANSFORMS),
        ('business-analytics.json', BIZ_TRANSFORMS),
    ]:
        filepath = f'{base}/{name}'
        print(f"=== {name} ===")
        fix_json_file(filepath, transforms)
        verify_queries(filepath)
        print()
