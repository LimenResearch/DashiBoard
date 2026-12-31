# DashiBoard

DashiBoard runs data pipelines (cards) over tables and tracks the runs that train and evaluate them. It is served by deployments that pick which extensions to load.

## Language

### Serving

**Deployment**:
A repository that serves DashiBoard with its own `dashiboard.toml`: which extensions are loaded, with which options. ExtendedDashiboard is Limen's internal deployment; each client gets its own.
_Avoid_: server repo, instance

**Data folder**:
The folder a deployment reads tables from and writes results to; every path in a call is relative to it. In a secured deployment it holds one folder per organization, and next to AgentGraph it is AgentGraph's artifact folder.
_Avoid_: data dir, storage, artifact folder (from DashiBoard's side)

**Extension**:
A package a deployment lists under `[extensions]`, which adds cards, run tracking or security to DashiBoard.
_Avoid_: plugin (for this meaning), add-on, module

**Plugin**:
An extension whose module is handed to the Streamliner parser so that it can register models, funnels and transforms (`is_plugin = true`).
_Avoid_: extension (for this narrower meaning)

### Runs

**Trained run**:
A run that fitted a pipeline on a table and keeps its pipeline, its weights and its key columns, so that it can be applied to new tables later.
_Avoid_: model, training job

**Key columns**:
The columns that together identify one row of a table. A run numbers rows in their order, and a result can be joined back on them.
_Avoid_: id_var, row id

### Security

**Security extension**:
The extension that makes DashiBoard a product of the Ottante platform: every call has a verified caller bound to an organization, every run is permitted and audited, and data are read and written sealed under the organization's key.
_Avoid_: security plugin, auth layer

**Organization**:
The tenant that owns runs, tables and keys. Every secured call acts inside exactly one.
_Avoid_: org account, tenant (in prose), customer

**Caller**:
Who a secured call acts for: a user, or a service account of the organization.
_Avoid_: client, requester

**Service account**:
A non-human caller of an organization, used when another product (such as AgentGraph) calls DashiBoard for a run that can outlast a user's sign-in. The person who started the run is recorded for the audit trail only.
_Avoid_: bot user, API user, technical user

**Sealed file**:
A file stored encrypted under its organization's key, in the format the platform specifies, readable only through that key.
_Avoid_: encrypted artifact, envelope (for the whole file)
