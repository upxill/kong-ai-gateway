# Run it in Azure

[Back to the README](../README.md)

`aks.sh` runs the containers of `compose.yaml` on one AKS cluster instead of this computer. They connect to the same two
gateways in Konnect, so the models, tools, agents, policies and logins stay exactly the same, and nothing is deployed with Terraform.

It needs `az login`, `kubectl`, and the files `.env.gateway`, `endpoints.*.env` and `certs/` in the project folder.

```bash
bash aks.sh up
docker compose stop
bash aks.sh test
```

| Command | What it does |
|---|---|
| `bash aks.sh up` | Shows the subscription and asks, creates the cluster, and starts everything. Run it again after changing a key, a version or `haproxy.cfg`. |
| `bash aks.sh test` | Runs `tests/test-all.sh` against the containers in Azure |
| `bash aks.sh connect` | Makes them reachable on the usual ports of this computer until Ctrl+C, for the other tests and tools |
| `bash aks.sh status` | Shows what is running |
| `bash aks.sh stop`, `bash aks.sh start` | Pauses and resumes the cluster. Wait 15 to 30 minutes between the two. |
| `bash aks.sh down` | Lists everything this script made in Azure, asks, deletes it, and checks that nothing is left. Konnect is not touched. |

**It costs money** from `up` until `down`, mostly for one virtual machine. `stop` ends the cost of the machine, not of its disk.

| On this computer | In Azure |
|---|---|
| Docker Compose | One AKS cluster with one machine, in the group `kong-ai-gateway-rg` |
| Container names | Kubernetes services with the same names, because the policies use them |
| `.env.gateway` and the private key | Kubernetes secrets |
| Ports on `localhost` | Nothing is public. `test` and `connect` open an encrypted tunnel to the usual ports. |

This is a lift and shift, so it has the same limits: east and west are two containers on one machine, and there is one Redis and one PII
service. Next would be a cluster in each of two regions, Azure Front Door with HTTPS, Azure Managed Redis and Azure Key Vault.

While the containers run in both places, each place counts tokens with its own Redis, so an app could use its limit twice.
