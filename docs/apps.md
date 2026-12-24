# Apps

[Back to the README](../README.md)

## Add an app

Every app that calls the gateway has one file in `apps/`. Its name is used everywhere: in `callers` of the other files, and in
the logs.

| App | Purpose |
|---|---|
| `kong-api` | The app that the tests and the AI tools use |
| `reports-app` | Named in no other file on purpose. `bash tests/test-access.sh` uses it to check that such an app is kept out. |

1. Register the app in Entra ID, and copy its **Application (client) ID**.
2. Copy the form on a new branch, and fill it in:

   ```bash
   git checkout main
   git pull
   git checkout -b add-support-app
   cp apps/_template.yaml apps/support-app.yaml
   ```

   ```yaml
   owner: support-team@example.com
   description: Answers customer questions
   client_id: ITS-CLIENT-ID
   ```

3. Add its name to `callers` in the files of the models, MCP servers and agents it needs.
4. Open a pull request, and [deploy it](deployments.md).

An app with a file can use the default model `chat` straight away, and nothing else until another file names it.

| Rule | Why |
|---|---|
| `owner` is an email address | Someone to call when the app misbehaves |
| `client_id` is an ID from Entra ID, and in one file only | The gateway finds the app by it |
| The name is not `nobody` and does not start with `app-` | Groups have these names, and an app would get their rights |
| Unknown fields are refused | Nobody puts a client secret here by accident |

To remove an app, take its name out of all other files, delete its file, and approve with `approve east deletes`.

## Call it with curl

Set the client secret of `kong-api` first. It is asked for and not shown:

```bash
read -s "CLIENT_SECRET?kong-api secret: "; export CLIENT_SECRET; echo
```

The first part gets a token, which lasts about an hour. The IDs come from `settings.yaml`.

```bash
TENANT=$(sed -n 's/^entra_tenant_id: *//p' settings.yaml)
API_ID=$(sed -n 's/^entra_api_id: *//p' settings.yaml)
TOKEN=$(curl -s https://login.microsoftonline.com/$TENANT/oauth2/v2.0/token \
  -d grant_type=client_credentials \
  -d client_id=$API_ID \
  -d scope=api://$API_ID/.default \
  --data-urlencode "client_secret=$CLIENT_SECRET" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])')

curl -i http://localhost:8000/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -H "Authorization: Bearer $TOKEN" \
  -d '{"model": "chat", "messages": [{"role": "user", "content": "Say hello"}]}'
```

## Call it with Postman

Create an environment with the variables `tenant_id` and `api_id`, from `settings.yaml`, and `client_secret`, marked as
sensitive. Then import these one at a time with **Import**.

```bash
curl --location 'https://login.microsoftonline.com/{{tenant_id}}/oauth2/v2.0/token' \
  --data-urlencode 'grant_type=client_credentials' \
  --data-urlencode 'client_id={{api_id}}' \
  --data-urlencode 'client_secret={{client_secret}}' \
  --data-urlencode 'scope=api://{{api_id}}/.default'
```

```bash
curl --location 'http://localhost:8000/v1/chat/completions' \
  --header 'Content-Type: application/json' \
  --header 'Authorization: Bearer {{access_token}}' \
  --data '{"model": "chat", "messages": [{"role": "user", "content": "Say hello"}]}'
```

In the first request, add this under **Scripts > Post-response**. It saves the token for the second one:

```javascript
pm.environment.set("access_token", pm.response.json().access_token);
```

Do not export the environment into the project folder, because it can contain the secret.

## Call it from code

Any OpenAI-compatible client works with a model's base URL, such as `http://localhost:8000/groq/v1`, its name, `groq`, and an
access token as its API key. Such clients send the key as `Authorization: Bearer`.
