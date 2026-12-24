# Setup

[Back to the README](../README.md)

## Build

This creates everything from nothing. If the gateways already exist in Konnect, see
[Working from a fresh copy](#working-from-a-fresh-copy) instead.

**Prerequisites:** Docker Desktop, Terraform 1.7 or later, a Konnect account and token, and API keys
for Gemini, Groq and NVIDIA.

```bash
# 1. Certificate for the connection to Konnect
mkdir -p certs
openssl req -new -x509 -nodes -newkey rsa:2048 -days 365 -subj "/CN=ai-gateway" \
  -keyout certs/data-plane.key -out certs/data-plane.crt
chmod 640 certs/data-plane.key

# 2. Provider keys, for the gateways only
read -s "KEY?Gemini key: "; echo
(umask 077; printf 'AI_GEMINI_API_KEY=%s\n' "$KEY" > .env.gateway)
read -s "KEY?Groq key: "; echo
printf 'AI_GROQ_AUTH=Bearer %s\n' "$KEY" >> .env.gateway
read -s "KEY?NVIDIA key: "; echo
printf 'AI_NVIDIA_AUTH=Bearer %s\n' "$KEY" >> .env.gateway
read -s "KEY?Datadog API key: "; echo
printf 'AI_DATADOG_API_KEY=%s\n' "$KEY" >> .env.gateway
curl -s https://api.datadoghq.com/api/v1/validate -H @<(printf 'DD-API-KEY: %s' "$KEY"); unset KEY; echo

# 3. Konnect
read -s "KONNECT_TOKEN?Konnect token: "; export KONNECT_TOKEN; echo
terraform -chdir=terraform init
for region in east west; do
  terraform -chdir=terraform workspace new $region
  terraform -chdir=terraform plan -out=$region.tfplan
  terraform -chdir=terraform apply $region.tfplan
  terraform -chdir=terraform output -raw endpoints > endpoints.$region.env
done

# 4. Gateways
docker compose up -d
```

## Working from a fresh copy

Git holds the setup and its state, but not the secrets. After cloning the repository:

1. Copy `certs/data-plane.key` and `.env.gateway` from the original folder. Do not send them by chat or email.
2. Prepare Terraform and write the Konnect addresses:

   ```bash
   terraform -chdir=terraform init
   for region in east west; do
     TF_WORKSPACE=$region terraform -chdir=terraform output -raw endpoints > endpoints.$region.env
   done
   ```

3. Run `docker compose up -d`.

Do not run `terraform workspace new`. Both workspaces come with the state.

## Moving or renaming the project folder

The containers mount files from the project folder by its full path, so stop them first and recreate them after:

```bash
docker compose down
cd .. && mv kong-ai-gateway new-name && cd new-name
docker compose up -d
TF_WORKSPACE=east terraform -chdir=terraform plan
```

The plan should show no changes, because nothing in Konnect depends on the folder. If a folder with the
new name already exists, `mv` puts this one inside it, so check first. Move the whole folder: `certs/`,
`.env.gateway` and the `endpoints` files are not in Git, except the public certificate.

## Rebuilding from nothing

This deletes both gateways in Konnect, with their usage data, and creates them again from the files. Nothing
answers in between. The provider keys, the certificate and the Entra apps are not touched. Merge or close open
pull requests and approval issues first.

1. Delete both regions, and record it in Git:

   ```bash
   git checkout main
   git pull
   docker compose down
   read -s "KONNECT_TOKEN?Konnect token: "; export KONNECT_TOKEN; echo
   terraform -chdir=terraform init
   TF_WORKSPACE=east terraform -chdir=terraform destroy
   TF_WORKSPACE=west terraform -chdir=terraform destroy
   git add terraform/terraform.tfstate.d
   git commit -m "Destroy both regions"
   git push
   ```

2. Deploy `both` through GitHub, as in [Applying changes](deployments.md).
3. The new gateways have new Konnect addresses, so write them again and start the containers:

   ```bash
   git pull
   for region in east west; do
     TF_WORKSPACE=$region terraform -chdir=terraform output -raw endpoints > endpoints.$region.env
   done
   docker compose up -d --force-recreate
   ```

Never delete the state files themselves. An empty state after `destroy` is correct.
