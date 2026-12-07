# Setting up a gateway bucket

A **gateway bucket** is a bucket whose only writer is the **gateway**: one Lambda function,
behind a function URL with `AuthType=AWS_IAM`, that fills a slot only after checking that the
caller may write under that chain's prefix and that the record's author is the caller
([ADR-0028](adr/0028-a-gateway-bucket-verifies-the-author-and-nothing-else.md)). Reads never
touch it. This page is the operator's contract: what to deploy, what IAM rights a writer or
reader principal must hold, how the author name is derived, and how a writer is onboarded.
Nothing here depends on which identity provider sits behind AWS IAM Identity Center, or on
Identity Center at all: an IAM user works, and so does any role whose session name is bound
by an identity provider.

The code, tests and build are under [`gateway/`](../gateway/README.md).

## What gets deployed

| resource | name | holds |
|---|---|---|
| S3 bucket | your choice, e.g. `chaintables-gateway-<account>-<region>` | the chains; public access blocked; the bucket policy below |
| IAM role | your choice, e.g. `chaintables-gateway` | the function's execution role: `s3:PutObject` on the bucket's keys, `s3:GetObject` and `s3:PutObjectTagging` on its attachment keys, `s3:ListBucket`, and nothing else on S3, plus its own log group |
| Lambda function | your choice, e.g. `chaintables-gateway` | `gateway/handler.py` with the policy config bundled as `policy.json`; `CHAINTABLES_BUCKET` in its environment |
| function URL | assigned by AWS: `https://<id>.lambda-url.<region>.on.aws/` | `AuthType=AWS_IAM`, buffered |

One gateway per bucket. The names are yours; the writer and reader permission sets (below)
name the bucket and the function, so fix the names before provisioning identity.

## The policy config

A JSON file, one per gateway, whose *contents* are private (never committed; `gateway/policy.json`
is git-ignored). It says which caller names may fill slots under which chain prefixes:

```json
{"format_version": 1,
 "rules": [{"prefix": "teams/alpha", "writers": ["alice@example.com", "bob@example.com"],
            "accounts": ["111122223333"], "roles": ["AWSReservedSSO_chaintables-writer_*"]},
           {"prefix": "teams/*",     "writers": ["carol@example.com"]},
           {"prefix": "",            "writers": ["root-writer"]}]}
```

- `prefix` is a glob matched case-sensitively against the whole chain prefix (`""` is the
  bucket root). For a slot that is the key up to its last `/`; for an attachment,
  `<prefix>/_attachments/<hash>`, it is the part before `/_attachments/`, so the rule that
  lets a caller write a chain lets it write that chain's attachments, and no other's. `*` matches any run of characters,
  `/` included. `*` is the only wildcard: a prefix holding `?`, `[` or `]` is refused when the
  gateway loads the policy.
- `writers` are caller names (next section), matched exactly and case-sensitively.
- `accounts` (optional): the caller's account, from its ARN, must be one of these 12-digit
  ids.
- `roles` (optional, needs `accounts`): the caller must be an assumed role whose role name
  (not its ARN or path) matches one of these globs, `*` the only wildcard. An IAM user never
  matches a rule with `roles`; give it a rule of its own. For Identity Center, pin the
  permission set's role, `AWSReservedSSO_<permission set>_*`: the suffix differs per account.
- A caller is allowed when any matching rule admits it: the rule lists its name, and its
  account and role satisfy the rule's `accounts` and `roles` where present. Creating a chain
  under an allowed prefix needs no separate right
  ([ADR-0039](adr/0039-a-policy-rule-may-pin-the-callers-account-and-role.md)).
- A policy with `accounts` or `roles` needs a gateway built from this repository at or after
  #82; an older gateway refuses it at startup.

Changing the policy is a rebuild and a redeploy: `build.sh --policy` bundles the file, and
`deploy.sh` updates the function's code in place.

## The author name

**Author = the text after the last `/` of the caller's ARN.** The client takes it from
`sts:GetCallerIdentity`, the gateway from the function URL's request context, and the gateway
refuses a record whose `client.user` differs from it. The gateway accepts only two principal
kinds:

| principal | ARN | author |
|---|---|---|
| IAM user | `arn:aws:iam::<account>:user/[path/]<name>` | the user name |
| assumed role | `arn:aws:sts::<account>:assumed-role/<role>/<session name>` | the session name |

Anything else — the account root, a service principal — is refused as `not_allowed`.

For an **Identity Center** session the session name is the Identity Center user name. With
an external identity provider federated over SAML and SCIM, that is whatever the SCIM
`userName` mapping supplies; with Entra ID mapped in the usual way it is the user principal
name. AWS documents this nowhere; it was verified live and the live gateway test
(`test/live/run.sh gateway`) re-verifies it. So a writer named `alice@example.com` in the policy is the Identity Center user whose
user name is exactly that.

**Only grant invoke to principals whose session name is bound.** An IAM user's name is
fixed, and Identity Center sets the session name itself. A plain IAM role that a caller can
assume with `sts:AssumeRole` lets the caller *choose* the session name, and with it the
author: never list such a role among the writers, and where a name could also be claimed
through such a role, pin the rule's `roles` to the ones whose session name is bound.
Cross-account writers are fine as long as the same holds on their side.

**A name is unique only within one account.** The policy lists names, not accounts, so every
account whose principals may invoke the function shares one namespace. An administrator of
any such account can create an IAM user, or provision an Identity Center user, named
`alice@example.com`, and the gateway takes that principal for alice. Pin each rule's
`accounts` to the accounts its writers actually come from; without that, grant invoke
(`--writer`) only to accounts whose administrators you would trust to write as any listed
name. Pinning `roles` too limits a name to Identity Center sessions against everyone in the
pinned accounts who cannot create roles, but not against those accounts' administrators,
since a role name is theirs to choose. Pinning only binds callers that come through the
function URL; anyone who may call Invoke without the function-URL condition can forge the
account and role as well as the name ([ADR-0036](adr/0036-only-the-function-url-may-invoke-the-gateway.md)).

## The IAM contract

### The execution role

Created by `deploy.sh`. Trusts `lambda.amazonaws.com`; two inline policies, the S3 one
(`chaintables-gateway-put`) generated by `gateway/policies.py`, which `setup-locked-bucket.sh`
also reads to compare the role's policy exactly:

```json
{"Sid": "PutSlots",        "Effect": "Allow", "Action": "s3:PutObject", "Resource": "arn:aws:s3:::<bucket>/*"}
{"Sid": "HeadAttachments", "Effect": "Allow", "Action": "s3:GetObject", "Resource": <attachments>}
{"Sid": "ListBucket",      "Effect": "Allow", "Action": "s3:ListBucket", "Resource": "arn:aws:s3:::<bucket>"}
{"Sid": "TagAttachments",  "Effect": "Allow", "Action": "s3:PutObjectTagging", "Resource": <attachments>}
{"Sid": "OwnLogs",  "Effect": "Allow", "Action": ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"],
 "Resource": "arn:aws:logs:<region>:<account>:log-group:/aws/lambda/<function>:*"}
```

`<attachments>` is the attachment keys as IAM resource patterns,
`["arn:aws:s3:::<bucket>/_attachments/<64 × ?>", "arn:aws:s3:::<bucket>/*/_attachments/<64 × ?>"]`:
`?` matches one character, so a slot key (12 digits) never ends one. The slot put needs no
`GetObject`; the mint route HEADs an attachment (`GetObject`, with `ListBucket` so that an
absent key is 404, not 403), and the URL it mints signs `x-amz-tagging`, which S3 refuses
without `PutObjectTagging` (ADR-0046). No managed policies.

### A writer principal

Must hold all four statements. As an Identity Center permission set, the inline policy is:

```json
{"Version": "2012-10-17",
 "Statement": [
  {"Sid": "ReadObjects", "Effect": "Allow", "Action": "s3:GetObject",  "Resource": "arn:aws:s3:::<bucket>/*"},
  {"Sid": "ListBucket",  "Effect": "Allow", "Action": "s3:ListBucket", "Resource": "arn:aws:s3:::<bucket>"},
  {"Sid": "InvokeGatewayUrl", "Effect": "Allow", "Action": "lambda:InvokeFunctionUrl",
   "Resource": "arn:aws:lambda:<region>:<account>:function:<function>",
   "Condition": {"StringEquals": {"lambda:FunctionUrlAuthType": "AWS_IAM"}}},
  {"Sid": "InvokeGatewayViaUrl", "Effect": "Allow", "Action": "lambda:InvokeFunction",
   "Resource": "arn:aws:lambda:<region>:<account>:function:<function>",
   "Condition": {"Bool": {"lambda:InvokedViaFunctionUrl": "true"}}}]}
```

Both `lambda:` actions are required: function URLs created since October 2025 check
`lambda:InvokeFunction` as well as `lambda:InvokeFunctionUrl`
([Control access to function URLs](https://docs.aws.amazon.com/lambda/latest/dg/urls-auth.html)).
A principal lacking either gets a 403 from AWS before the handler runs, which the client
reports as `WriteRefusedError` with `reason = "forbidden"`.

**Keep the `InvokedViaFunctionUrl` condition.** Without it, the principal can call the
Lambda Invoke API directly with a hand-built event, and the event's authorizer, which is
where the gateway reads the caller, can then name anyone (ADR-0036). The same holds for any
principal whose own policy grants `lambda:InvokeFunction` or `lambda:*` on the function or
on `*` with no such condition, `AdministratorAccess` and `PowerUserAccess` among them: such a
principal can write as any listed name.

The reads are direct: the client's fetch, stat, list and the read-back after a commit go to
S3, not through the gateway. Nothing in a writer's policy grants `PutObject`.

### A reader principal

The two S3 statements only (`ReadObjects`, `ListBucket`).

### Same account or cross account

For a principal in the **same account** as the bucket and the function, the identity policy
above is sufficient, and `deploy.sh` needs no `--writer`/`--reader`. For a principal in
**another account**, the resource side must grant too: pass its ARN as `--writer` (both
invoke actions on the function, `lambda:InvokeFunction` only via the URL, plus reads in the
bucket policy) or `--reader` (reads in the
bucket policy). A role named this way must exist when the script runs; S3 rejects a policy
naming a role that does not. Every redeploy must name them all again: a principal an earlier
deployment granted but this one is not given is a refusal before any change, and only
`--revoke-unlisted` revokes it.

### The bucket policy

`deploy.sh` writes these statements, and they are what make the bucket a gateway bucket.
It merges them by `Sid` into the policy in place: it rewrites its own (`GatewayPuts`,
`OnlyTheGatewayPuts`, `DenyInsecureTransport`, `DenyPresignedSlotPuts`, `DenyGatewayPresignedNonPuts`,
`Read<n>`, all generated by `gateway/policies.py`) and keeps every other statement, such as a
locked bucket's denies (ADR-0037).

```json
{"Version": "2012-10-17",
 "Statement": [
  {"Sid": "GatewayPuts", "Effect": "Allow", "Principal": {"AWS": "arn:aws:iam::<account>:role/<role>"},
   "Action": "s3:PutObject", "Resource": "arn:aws:s3:::<bucket>/*"},
  {"Sid": "OnlyTheGatewayPuts", "Effect": "Deny", "Principal": "*",
   "Action": "s3:PutObject", "Resource": "arn:aws:s3:::<bucket>/*",
   "Condition": {"ArnNotEquals": {"aws:PrincipalArn": "arn:aws:iam::<account>:role/<role>"}}},
  {"Sid": "DenyInsecureTransport", "Effect": "Deny", "Principal": "*",
   "Action": "s3:*", "Resource": ["arn:aws:s3:::<bucket>", "arn:aws:s3:::<bucket>/*"],
   "Condition": {"Bool": {"aws:SecureTransport": "false"}}},
  {"Sid": "DenyPresignedSlotPuts", "Effect": "Deny", "Principal": "*",
   "Action": ["s3:PutObject", "s3:PutObjectRetention", "s3:PutObjectTagging"], "NotResource": <attachments>,
   "Condition": {"StringNotEquals": {"s3:authType": "REST-HEADER"}}},
  {"Sid": "DenyGatewayPresignedNonPuts", "Effect": "Deny", "Principal": "*",
   "NotAction": ["s3:PutObject", "s3:PutObjectRetention", "s3:PutObjectTagging"],
   "Resource": ["arn:aws:s3:::<bucket>", "arn:aws:s3:::<bucket>/*"],
   "Condition": {"ArnEquals": {"aws:PrincipalArn": "arn:aws:iam::<account>:role/<role>"},
                 "StringNotEquals": {"s3:authType": "REST-HEADER"}}},
  {"Sid": "Read1", "Effect": "Allow", "Principal": {"AWS": "<each --reader and --writer ARN>"},
   "Action": ["s3:GetObject", "s3:ListBucket"], "Resource": ["arn:aws:s3:::<bucket>", "arn:aws:s3:::<bucket>/*"]}]}
```

The Deny is the guarantee: only the gateway can fill a slot, and an administrator with
`s3:*` on the account cannot either. `DenyPresignedSlotPuts` keeps every request not signed
in a header, a presigned URL (`REST-QUERY-STRING`) or a browser-form POST (`POST`), to
attachment keys, so a gateway bug cannot mint a working URL or form for a slot, which would
bypass the author check (ADR-0046). It names
`s3:PutObjectRetention` and `s3:PutObjectTagging` too, since S3 also authorizes those for a put
that carries lock headers or a tag (AWS, "Required permissions for Amazon S3 API
operations"). `DenyGatewayPresignedNonPuts` refuses the execution role every other action so
signed: whatever signs as the role, a gateway bug or the probe's signer Lambda, can sign
nothing but a put (#92). Those three actions cannot be denied it, or every minted upload
would be refused; on an attachment key a role-signed URL can still change the tags or, within
a locked bucket's cap, the retention. The pattern cannot spell "64 lowercase hex": a
slot under a contrived prefix whose last 64 characters span a `/`, such as
`p/_attachments/<51 characters>/<12 digits>`, still matches. Every such key has a prefix
segment `_attachments`, which neither a client nor the gateway accepts (#92), so it is never
a slot of any chain. What the policy does **not** prevent: an administrator
can still delete objects, and can rewrite this policy. And an administrator whose policy
grants `lambda:InvokeFunction` without the `InvokedViaFunctionUrl` condition can have the
gateway fill a slot under any listed name (ADR-0036). The trust boundary is one fact wide, that
a record in the bucket names the principal that filled its slot and that principal was
allowed to (ADR-0028); it is not tamper-evidence against the account's owners.

## A locked bucket

A gateway bucket may additionally be a **locked bucket**: Object Lock on, SSE-KMS with one
customer-managed key, and a bucket policy that refuses a put unless it is encrypted with that
key and carries a COMPLIANCE retention. Deploy the gateway with
`--env CHAINTABLES_KMS_KEY_ARN=<key ARN> --env CHAINTABLES_RETENTION_DAYS=<n>` and every put
carries SSE-KMS with that key (bucket key on), `COMPLIANCE` retention until now + n days, a
SHA-256 checksum of the body. Locking adds no rule about keys: a locked bucket takes a slot
under any prefix a plain one does, and a deployment that wants a naming convention states it
in the policy file's globs (ADR-0031). The gateway tags no record (an attachment carries the tag its minted URL signs, ADR-0046); the retention date is
S3's own (`GetObjectRetention`). Nobody may call `DeleteObject`: Object Lock allows one
without a version id, which adds a delete marker, and the slot would then read as absent and
be filled again. Break glass by editing the bucket policy. For the same reason a locked
bucket must have no lifecycle rule that expires current versions (ADR-0038), and nobody may
change its lifecycle configuration at all (ADR-0042): set up any storage-class transitions
before the setup, or break glass for them later. The execution
role also needs `s3:PutObjectRetention`, `s3:GetObjectRetention` on the attachment keys (the
mint route reads a present attachment's retain-until before it extends it), and
`kms:GenerateDataKey` on the key, and every reader `kms:Decrypt`; `deploy.sh` grants none of
those. COMPLIANCE cannot be undone, so the bucket policy also caps every retention, for every
principal, at n + 3 whole days (`DenyLongRetention`, `s3:object-lock-remaining-retention-days` on
`PutObject` and `PutObjectRetention`; S3 rounds the remaining days down, so a date under n + 4
days passes): the gateway's latest date is about n + 1.5 days, and a
bug or a role-signed URL cannot lock anything for longer (#92).

`gateway/setup-locked-bucket.sh` establishes all of it, and is as generic and idempotent as
`deploy.sh`, which it runs: the key and its policy, the bucket with Object Lock and default
SSE-KMS, the gateway with the two variables, the role's extra grants, and the deny statements
merged into the bucket policy by `Sid`. It then reads the configuration back, compares
every bucket policy statement with what it put, reads the execution role's two S3 policies
back and compares both exactly (`deploy.sh`'s with what `gateway/policies.py` generates), refuses a lifecycle rule that expires
current versions, and proves a bare `PutObject`, a `DeleteObject` and a lifecycle change are
denied.
Re-run it, not `deploy.sh`, to redeploy a locked bucket's gateway, naming every
cross-account `--writer` and `--reader` each time: it passes them, and `--revoke-unlisted`,
to `deploy.sh`, which refuses to drop a grant it is not given. `--print-policies` (with
`--retention-days`, for the cap) shows the three policies without an AWS call. A changed
`--retention-days` moves the cap: a longer n raises it before the new gateway is deployed, a
shorter one lowers it only after, so the cap never refuses what a running gateway writes.

```sh
AWS_PROFILE=<admin profile> gateway/setup-locked-bucket.sh \
    --account <id> --region <region> --bucket <bucket> --function <function> --role <role> \
    --alias alias/<key alias> --retention-days <n> --policy <private dir>/policy.json \
    --permission-set <readers' permission set> --out <private dir>/<bucket>.env \
    [--writer <cross-account writer ARN>]... [--reader <cross-account reader ARN>]...
```

Object Lock can only be enabled when a bucket is created, so the script refuses an existing
bucket without it. COMPLIANCE retention cannot be shortened by anyone,
including the account root, until it expires.

## Deploying

Prerequisites: the AWS CLI v2, `uv`, `python3`, and administrator credentials for the
account in the ambient CLI configuration (`AWS_PROFILE=<admin profile>`).

```sh
gateway/build.sh --arch arm64 --policy <private dir>/policy.json
AWS_PROFILE=<admin profile> gateway/deploy.sh \
    --bucket <bucket> --function <function> --region <region> --role <role> \
    --zip gateway/build/gateway-arm64.zip \
    [--writer <cross-account writer ARN>]... [--reader <cross-account reader ARN>]... [--revoke-unlisted]
```

Every account-specific value is an argument with no default. The script is idempotent: it
creates what is missing and updates what exists, so a rebuilt zip or a changed policy is
deployed by running it again; it refuses a zip whose `handler.py` is not the repository's, so
rebuild first. A locked bucket is the exception: it is redeployed with
`setup-locked-bucket.sh`, and `deploy.sh` refuses a bucket with Object Lock unless it is given
both `CHAINTABLES_KMS_KEY_ARN` and `CHAINTABLES_RETENTION_DAYS`, so that a bare redeploy
cannot strip the retention from every later put (ADR-0037). Its last step invokes the
function twice, with an unauthenticated `PUT /` and `POST /mint`, each of which must come back `403 not_allowed`: that proves the zip imports
in the Lambda runtime (the `cbor2` extension matches the architecture), the bundled
`policy.json` parses, and `CHAINTABLES_BUCKET` is set. It prints the function URL, which
writers pass to `Chain` as `gateway`.

Keep the real invocation, the policy contents, the URL and the ARNs outside the repository.

## Onboarding a writer

Three independent gates, each with its own failure:

1. **Sign-in**: the person is assigned to the identity provider's Identity Center
   application. Missing: `aws sso login` refuses them.
2. **AWS rights**: a writer permission-set assignment for the account. Missing:
   `WriteRefusedError` with `reason = "forbidden"`.
3. **The gateway policy** lists their name under the prefix. Missing: `WriteRefusedError`
   with `reason = "not_allowed"`.

A reader needs gates 1 and 2 with the reader permission set.

If `aws sso login`'s browser flow cannot reach the `oidc.<region>.amazonaws.com/authorize`
page (some browsers block it), `aws sso login --use-device-code` works.

## Using it from Julia

The bucket, its region, its gateway and the writer's profile are facts about this one
deployment and must agree — the bucket and the gateway 1:1, the profile's permission set
scoped to exactly that bucket and that function. Hold them as one `Bucket` value
(ADR-0029), defined once in the package that uses the bucket, never in this repository:

```julia
const BUCKET = ChainTables.Bucket("<bucket>"; region = "<region>",
                                  gateway = "https://<id>.lambda-url.<region>.on.aws", profile = "<profile>")
```

A writer logs in once per session, from a shell or from Julia, and builds chains from the
value:

```sh
aws sso login --profile <profile>            # --use-device-code if the browser cannot reach the authorize page
```

```julia
ChainTables.sso_login(BUCKET)                # the same command; sso_login(BUCKET; device_code = true) for the device flow
chain = ChainTables.Chain(BUCKET, prefix)    # credentials = ChainTables.sso_credentials(BUCKET.profile)
```

`Chain(BUCKET, prefix; kw...)` delegates to the long form,
`Chain("<bucket>", prefix; gateway, region, credentials = ChainTables.sso_credentials("<profile>"))`,
and passes every other `Chain` keyword through. `profile = "<mine>"` replaces the bucket's
profile (profile names are local to each `~/.aws/config`), `credentials = …` replaces the
profile altogether, and `region` and `gateway` are refused, being the bucket's to say. With
a supplied `store` (`ChainTables.Testing.InMemoryObjectStore()`) the gateway is not
forwarded, so a package's tests use its production `Bucket`.

**Login is never triggered by an operation.** `sso_login` opens a browser and blocks, so it
runs only when called. The one opt-in is `Chain(BUCKET, prefix; login = true)` (or
`sso_credentials(profile; login = true)`): in an interactive session, an expired session
logs in once and carries on; in a script or a job it raises as below rather than block.

`sso_credentials` reads the CLI's own cache of the login through
`aws configure export-credentials --profile <profile> --format env-no-export`, keeps the
result, and runs the CLI again only within five minutes of the expiry it reported, so a
long-lived process outlives one set of temporary credentials without a second login for as
long as the SSO session lasts. It needs the AWS CLI v2 on `PATH`, only when called. Without
a login, with an expired session, or with an unknown profile, `Chain` fails at construction
(credentials resolve then, ADR-0019) with the CLI's message and the login command to run.

The `profile` is an SSO profile in `~/.aws/config` (`aws configure sso` writes one) naming the
Identity Center start URL, the account and the writer permission set; nothing about it is
ChainTables-specific. Any other credentials the CLI can export work the same way, and so do
the `credentials` forms a plain bucket takes: a `ChainTables.Credentials`, or `nothing` for
the `AWS_*` environment that `aws-vault exec` injects.

The `region` must agree with the one in the URL, the author is fetched from STS at the
first write, and a record over 4 MiB fails at commit before any call is made. A gateway
fills the bucket of its own deployment whatever bucket the client names, so the client
checks: after the gateway's `200` it reads the slot back from the bucket it reads, and a `Bucket`
pairing a bucket with another bucket's gateway raises `GatewayMismatchError` at the first
`create_chain` or `commit!` instead of committing where nobody reads. The record that was
written stays in the gateway's bucket, for its operator to look at. The live gateway test
(`test/live/test_gateway_workflow.jl`, run with `test/live/run.sh gateway` from a git-ignored `env/live.env`;
[ADR-0030](adr/0030-live-tests-are-a-separate-command-configured-from-outside-and-never-skip.md))
is this section end to end: it constructs the chain exactly like this and commits, races and
is refused against the real bucket.
