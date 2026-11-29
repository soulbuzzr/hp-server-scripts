#!/bin/bash
# Wait up to 5 min for immich_server to be running AND healthy
for i in $(seq 1 100); do
  s=$(docker inspect -f '{{.State.Running}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' immich_server 2>/dev/null)
  [ "$s" = "true healthy" ] && exit 0
  sleep 3
done
echo "immich_server not healthy after 300s (last: $s)" >&2
exit 1
