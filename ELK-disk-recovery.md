# ELK System Disk Read-Only Recovery

## Architecture

- **ELK stack path**: `/opt/stack/elk` (Docker Compose)
- **ES data path**: `/opt/stack/elk/data/es_data/nodes/0/indices/`
- **ES host IP**: `192.168.12.15`
- **Filesystem**: LVM on ext4 (`/dev/mapper/ubuntu--vg-lv_root` and `/dev/mapper/vg_app-lv_opt`)
- **Nginx service**: `nginx.tcp.service`
- **File Browser**: `fileconsole.service`
- **Monitoring**: `netdata`, `oneagent` (Dynatrace)

---

## 1. Diagnose

```bash
# Check if root is read-only
mount | grep " / "

# Check disk usage (root at 47% does NOT mean it's full—it's corruption)
df -h

# Check for filesystem errors
dmesg | grep -i "fsck\|recovering\|journal\|error"

# Typical symptom: EXT4-fs warning
# EXT4-fs (dm-0): warning: mounting fs with errors, running e2fsck is recommended
```

---

## 2. Stop Services Holding /opt

These services hold file handles on `/opt` and prevent `remount,ro`.

**⚠️ After a reboot, services auto-start automatically.** You can stop them individually or use `fuser -km /opt` to kill everything at once.

```bash
# Option A: Stop each service (for minimal disruption)
systemctl stop nginx.tcp.service    # reverse proxy
systemctl stop fileconsole           # File Browser v2
systemctl stop portainer             # Docker management UI
systemctl stop netdata               # monitoring
systemctl stop oneagent              # Dynatrace
systemctl stop docker                # Docker daemon
systemctl stop containerd 2>/dev/null

# Option B: Force-kill all processes on /opt (quickest)
fuser -km /opt
sleep 2
```

**Note on `fuser` access codes**:
- `F..e` = open file descriptor
- `....m` = memory-mapped files (libraries)
- `...e.` = current working directory
- `..c..` = using it as working directory

Both `F..e` and `....m` prevent `remount,ro`. `fuser -km` kills all of them.

Verify only kernel mount remains:
```bash
fuser -vm /opt
# Expected: only "root kernel mount /opt"
```

---

## 3. Fix Root Filesystem

Root can be fixed while running (it's mounted):

```bash
fsck -y /dev/mapper/ubuntu--vg-lv_root
# Output: "FILE SYSTEM WAS MODIFIED ***** REBOOT SYSTEM *****"
```

---

## 4. Fix /opt Filesystem

`/opt` requires remount as read-only:

```bash
# Remount ro (must be done after stopping all services)
mount -o remount,ro /opt

# If this fails with "mount point is busy", you missed a process
# Check with: fuser -vm /opt
# Kill remaining: fuser -km /opt

# Run fsck (will fail if device is still mounted rw)
fsck -y /dev/mapper/vg_app-lv_opt

# Remount rw
mount -o remount,rw /opt
```

If `mount -o remount,ro /opt` succeeds but `fsck` still says "device is mounted":

```bash
# Remount made it ro, but NOT unmounted. Try:
umount /opt

# If umount fails: "target is busy" even after fuser -km
# → Kernel reference won't release — must reboot
shutdown -r now
```

---

## 5. Reboot/Fsck Alternative

If the live fsck fights you, schedule boot-time checks:

```bash
# Force fsck on next boot on both LVs
tune2fs -c 1 /dev/mapper/ubuntu--vg-lv_root
tune2fs -c 1 /dev/mapper/vg_app-lv_opt

# Reboot — fsck runs automatically during boot
shutdown -r now
```

After reboot, verify:

```bash
mount | grep " / "     # Should show "rw"
mount | grep /opt      # Should show "rw"
df -h
```

---

## 6. Restart Services

```bash
systemctl start docker
systemctl start nginx.tcp.service
systemctl start netdata
systemctl start oneagent 2>/dev/null
systemctl start fileconsole
cd /opt/stack/elk && docker-compose up -d
```

---

## 7. Recovery After ES Index Deletion

If you deleted ES indices directly from disk (to free space), ES fails to start:

```
failed to find metadata for existing index [location: UUID, generation: N]
```

Fix — clear stale cluster metadata:

```bash
# After deleting /opt/stack/elk/data/es_data/nodes/0/indices/*
rm -rf /opt/stack/elk/data/es_data/nodes/0/_state/*
rm -f /opt/stack/elk/data/es_data/nodes/0/node.lock

# Or nuclear (delete entire node state)
rm -rf /opt/stack/elk/data/es_data/nodes/0/*

# Restart ES
docker restart elasticsearch
sleep 20
curl -s 'http://192.168.12.15:9200/_cat/health?v'
```

---

## 8. Prevention

Prevent ELK corruption from future disk-full events:

1. **Set ES watermark limits** in `elasticsearch.yml`:
   ```yaml
   cluster.routing.allocation.disk.watermark.low: 80%
   cluster.routing.allocation.disk.watermark.high: 85%
   cluster.routing.allocation.disk.watermark.flood_stage: 90%
   ```

2. **Monitor disk** with a cron job or netdata alert:
   ```bash
   # Notify if /opt > 85%
   df -h /opt | awk 'NR==2 {gsub(/%/,"",$5); if ($5>85) print "WARN: /opt at "$5"%"}' 
   ```

3. **Check /var/log size** — can accumulate quickly:
   ```bash
   du -sh /var/log/
   journalctl --vacuum-size=500M
   ```

---

## Service Reference

| Service | Systemd name | Command |
|---|---|---|
| Nginx reverse proxy | `nginx.tcp.service` | `systemctl [stop/start/status] nginx.tcp.service` |
| File Browser v2 | `fileconsole.service` | `systemctl [stop/start/status] fileconsole` |
| Portainer (Docker UI) | `portainer` | `systemctl [stop/start/status] portainer` |
| Netdata monitoring | `netdata` | `systemctl [stop/start/status] netdata` |
| Dynatrace agent | `oneagent` | `systemctl [stop/start/status] oneagent` |
| Docker | `docker` | `systemctl [stop/start/status] docker` |
| Elasticsearch (Docker) | — | `cd /opt/stack/elk && docker-compose [stop/start] elasticsearch` |
