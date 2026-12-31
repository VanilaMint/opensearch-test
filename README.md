# OpenSearch 3-Node Cluster + HAProxy Local Lab (Stage 2: mTLS + Optional Client TLS)

Minimal local Docker Compose lab simulating a **3-node OpenSearch cluster (2 DC + 1 DR)** behind **HAProxy**, mirroring a real RHEL 8 VM layout (`opensearch.yml` per node) with:
- **Node-to-node mTLS** on the transport layer (`:9300`) verified via a shared Root CA and `plugins.security.nodes_dn`.
- **HTTPS with optional client TLS** (`clientauth_mode: OPTIONAL`) on the HTTP layer (`:9200`) so `securityadmin.sh` and mTLS clients can authenticate with client certificates while regular HTTPS/basic-auth clients and HAProxy health checks work without one.
- **HAProxy TLS passthrough** (`mode tcp`) on `:9200` with verified Layer 7 HTTPS health checks against each node's certificate.

## Topology & Ports

| Service  | Role                                        | Host Endpoint                  |
|----------|---------------------------------------------|--------------------------------|
| `haproxy`| Client entrypoint (leastconn TLS passthrough)| `https://localhost:9200`       |
| `haproxy`| Live HAProxy stats dashboard                | `http://localhost:8404/stats`  |
| `os-dc1` | Primary DC node 1 (direct HTTPS inspect)    | `https://localhost:9201`       |
| `os-dc2` | Primary DC node 2 (direct HTTPS inspect)    | `https://localhost:9202`       |
| `os-dr1` | DR node 3 (direct HTTPS inspect)            | `https://localhost:9203`       |

> **Note:** OpenSearch version (`OPENSEARCH_VERSION`) and JVM heap (`OPENSEARCH_JAVA_OPTS`) are configured in `.env`. If you want to test a different release or use a tag already pulled locally, edit `OPENSEARCH_VERSION` in `.env` before starting.

---

## 1. Prerequisite (Windows / Docker Desktop WSL2)

OpenSearch requires `vm.max_map_count` to be at least `262144` so Lucene can memory-map index files. If any OpenSearch container exits immediately with a `max virtual memory areas vm.max_map_count [65530] is too low` error, run this from PowerShell:

```powershell
wsl -d docker-desktop sysctl -w vm.max_map_count=262144
```

*(On RHEL 8 VMs, persist this permanently with `vm.max_map_count=262144` in `/etc/sysctl.d/99-opensearch.conf` and run `sysctl --system`.)*

---

## 2. Certificates, Startup & `securityadmin.sh`

### Generate local TLS certificates
Generated `.pem` certificates and private keys in `certs/` are gitignored so keys are never committed. Before your first `docker compose up -d` on a fresh clone (or anytime you want to regenerate them), run from Git Bash, WSL, or Linux:

```bash
bash certs/generate-certs.sh
```

### Lifecycle commands

```bash
# Start all 3 OpenSearch nodes and HAProxy in the background
docker compose up -d

# Check running containers
docker compose ps

# Follow logs for the entire stack (or a single service, e.g. os-dc1 / haproxy)
docker compose logs -f
docker compose logs -f os-dc1

# Stop containers while keeping data volumes (and initialized security index) intact
docker compose down

# Wipe everything (containers + named data volumes) for a clean slate
docker compose down -v
```

### Initialize OpenSearch Security via `securityadmin.sh`
Because `plugins.security.allow_default_init_securityindex: false` mirrors a real RHEL 8 deployment, run `securityadmin.sh` **once** after a fresh start (or after `docker compose down -v`). Give the 3 nodes ~25–30 seconds to form the cluster over transport mTLS (`:9300`), then run:

```bash
docker exec os-dc1 /usr/share/opensearch/plugins/opensearch-security/tools/securityadmin.sh \
  -cd /usr/share/opensearch/config/opensearch-security/ \
  -icl -h os-dc1 -p 9200 \
  -cacert /usr/share/opensearch/config/certs/root-ca.pem \
  -cert /usr/share/opensearch/config/certs/admin.pem \
  -key /usr/share/opensearch/config/certs/admin-key.pem
```

> **What happens in HAProxy:** Before `securityadmin.sh` runs, OpenSearch returns `503` ("OpenSearch Security not initialized"), so HAProxy marks all backends `DOWN`. Once `securityadmin.sh` finishes, nodes return `401` to unauthenticated health checks and all 3 backends flip to `UP` on `http://localhost:8404/stats`.

---

## 3. Verify the Cluster, mTLS & Optional Client TLS

> **Windows shell tip:** Run the `curl` commands below in **Git Bash** or **WSL** (which ship OpenSSL-backed `curl`). Built-in Windows PowerShell `curl.exe` uses Schannel: for basic-auth HTTPS commands you must add `--ssl-no-revoke`, and Schannel cannot load raw PEM `--cert`/`--key` client certificates.

*(Default lab credentials from OpenSearch's built-in `internal_users.yml` are `admin` / `admin`.)*

### 1) Verify `securityadmin.sh` admin mTLS through HAProxy (`:9200`)
Confirms `clientauth_mode: OPTIONAL` + HAProxy TLS passthrough authenticate the admin certificate (`"is_admin": true`):
```bash
docker exec os-dc1 /usr/share/opensearch/plugins/opensearch-security/tools/securityadmin.sh \
  -w -h haproxy -p 9200 \
  -cacert /usr/share/opensearch/config/certs/root-ca.pem \
  -cert /usr/share/opensearch/config/certs/admin.pem \
  -key /usr/share/opensearch/config/certs/admin-key.pem
```

### 2) Verify HTTPS without a client cert (Basic Auth) & transport mTLS cluster health
A `green` cluster with `3` nodes proves **inter-node transport mTLS (`:9300`)** succeeded, while connecting without `--cert` proves **`clientauth_mode: OPTIONAL`** allows non-mTLS clients:
```bash
curl -s --cacert certs/root-ca.pem -u admin:admin "https://localhost:9200/_cluster/health?pretty"
curl -s --cacert certs/root-ca.pem -u admin:admin "https://localhost:9200/_cat/nodes?v"

# Verify authinfo shows basic auth with 0 client peer certificates
curl -s --cacert certs/root-ca.pem -u admin:admin "https://localhost:9200/_plugins/_security/authinfo?pretty"
```
*(In `/_cat/nodes?v`, the node marked `*` in the `cluster_manager` column is the current elected cluster manager.)*

### 3) Verify HTTPS WITH a client TLS cert (end-to-end mTLS through HAProxy)
Authenticate using **only** the client certificate (no `-u` password) and inspect both HTTP and Transport TLS certificates loaded on the cluster:
```bash
# Should return user_name "CN=admin,OU=Admin,O=OpenSearchLab,C=US" and peer_certificates "2"
curl -s --cacert certs/root-ca.pem \
  --cert certs/admin.pem --key certs/admin-key.pem \
  "https://localhost:9200/_plugins/_security/authinfo?pretty"

# Inspect active HTTP (:9200) and Transport (:9300) certificates directly from OpenSearch
curl -s --cacert certs/root-ca.pem \
  --cert certs/admin.pem --key certs/admin-key.pem \
  "https://localhost:9200/_plugins/_security/api/ssl/certs?pretty"
```

### 4) Negative security checks (plaintext HTTP & unauthenticated HTTPS)
```bash
# Plain HTTP must fail (empty reply / connection reset)
curl -i "http://localhost:9200/_cluster/health"

# HTTPS without credentials or client cert must return HTTP 401 Unauthorized
curl -i --cacert certs/root-ca.pem "https://localhost:9200/_cluster/health"
```

### 5) Create a test index (1 replica) and inspect shard placement
Primary (`p`) and replica (`r`) shards will always be placed on *different* nodes:
```bash
curl -s --cacert certs/root-ca.pem -u admin:admin \
  -X PUT "https://localhost:9200/lab-test" \
  -H "Content-Type: application/json" \
  -d '{"settings":{"number_of_shards":1,"number_of_replicas":1}}'

curl -s --cacert certs/root-ca.pem -u admin:admin "https://localhost:9200/_cat/shards/lab-test?v"
```

### 6) Quick manual failover check
Stop one DC node (`os-dc2`). Quorum (2 of 3) stays intact, HAProxy marks `os-dc2` DOWN within ~6 seconds (visible at `http://localhost:8404/stats`), and HTTPS/mTLS queries to `https://localhost:9200` continue working:
```bash
docker stop os-dc2

# Wait ~6 seconds, then verify HAProxy still serves the surviving 2-node cluster
curl -s --cacert certs/root-ca.pem -u admin:admin "https://localhost:9200/_cluster/health?pretty"
curl -s --cacert certs/root-ca.pem -u admin:admin "https://localhost:9200/_cat/nodes?v"

# Bring os-dc2 back and watch shards/health return to green
docker start os-dc2
```

*(Optional: remove the test index afterward with `curl --cacert certs/root-ca.pem -u admin:admin -X DELETE "https://localhost:9200/lab-test"`.)*

---

## Notes for RHEL 8 Production & Future Stages
- `tests/` — Reserved for future automated HA, failover, and indexing test scripts.
- `config/os-dr1.yml` — Contains a commented example showing how to switch `os-dr1` to a tiebreaker-only node (`[ cluster_manager, voting_only ]`).
- **Before RHEL 8 deployment**:
  - Replace the built-in demo `admin:admin` bcrypt hash in `internal_users.yml` using `plugins/opensearch-security/tools/hash.sh`.
  - Include each VM's static LAN IP in its certificate SAN and enable `plugins.security.ssl.transport.enforce_hostname_verification: true`.
  - Restrict private key permissions (`chmod 600 *-key.pem && chown opensearch:opensearch *.pem`).
