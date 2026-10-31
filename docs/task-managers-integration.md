# Hawk: Task Manager Integration — Auto Task Creation & Fix with Copilot

> Working title: **Automatic Error Fixing / Task Manager Integration**

---

## 0. Terminology

- **Project** — A project in Hawk.
- **Event** — An error event (or an aggregated error document) stored in `events:<projectId>`.
- **Original Event** — The original error representation (stacktrace, message, etc.).
- **groupHash** — Identifier that groups identical errors. Based on event title.
- **totalCount** — Total number of error repetitions for all time. Original Event property.
- **Task Manager** — External system for tracking tasks (GitHub, Jira, etc.).
- **Task Manager Item** — A universal representation of an external task linked to an Event.

---

## 1. Goal

1. Automatically create a task (GitHub Issue) when an error reaches a repetition threshold (`totalCount`).
2. Store the link between an error and an external task directly in `events:<projectId>`.
3. Allow manual actions:
   - create a task
   - trigger automatic fixing via an agent (Copilot for GitHub)
4. Design the system to be extensible for other task managers (Jira, Linear, etc.).

---

## 2. Flow

1. Workspace admin opend Project Settings → **Task Manager Integration**
2. Connected GitHub Repository
   - See [GitHub Connection Flow](#9-github-connection-flow)
3. Enable Auto Task Creation
4. Specify threshold for auto task creation
5. Enable Assign Agent to new tasks
6. Hawk Worker "TaskManager" is running by schedule and creates tasks for events with totalCount >= threshold
7. Task is created by connected integration (GitHub) **using installation access token** (on behalf of GitHub App)
8. Copilot is assigned to the task **using user-to-server OAuth token** (on behalf of a delegate user from `user.githubAuthorizations`)
   - Note: Copilot assignment requires user-level permissions and cannot be done with installation tokens alone
9. Copilot fixes the issue and opens a PR.
10. User is needed to review the PR and merge it. 

--

## 3. UI / UX

### 3.1 Project Settings → **Task Manager Integration**

**Connect button**

- If workspace has no GitHub installations:
  - Button: **Connect GitHub Repository** → initiates GitHub App install flow
- If workspace already has GitHub installations:
  - Show **Repo Picker** directly (no install screen needed)
  - User selects repository from the list of repositories available through existing installation(s)
- After connection:
  - `Connected to owner/repo`
  - Actions: **Change**, **Disconnect**

**Auto Task Creation**

- Field: **Create Issue when total repeats ≥ N**
  - integer, min = 1
- Description: *Uses total number of error repetitions for all time (**`totalCount`**).*

**Agent**

- Switch: **Assign agent to new tasks**
- Description: *If the agent is unavailable, the task will be created without an assignee.*

---

### 3.2 Error page (Event details)

**Task Manager block**

Possible states:

1. Task already exists

   - Button-link: **Issue #123**

2. No task exists

   - Button: **Create an Issue**

3. Action button (visible when a task manager is connected)

   - **Fix with Copilot**
     - If no task exists → creates it
     - Then tries to assign the agent (best-effort)

---

## 4. Data Storage

### 4.1 Workspace document (`workspaces`)

GitHub App installations are stored at the **workspace level**, because GitHub issues an `installationId` per organization/account — not per repository or per project. One workspace may have multiple installations (e.g. one for the client's GitHub org, another for a personal account).

```ts
workspace.integrations.github.installations = [
  {
    installationId: number,

    /* where the GitHub App is installed */
    account: {
      id: number,
      login: string,
      type: 'User' | 'Organization'
    },

    /* who connected it (for audit) */
    connectedByHawkUserId: string,
    connectedAt: Date,
    updatedAt: Date,

    /* delegate for agent actions in Worker */
    delegatedUser: {
      hawkUserId: string,
      githubUserId: number,
      githubLogin: string,
      status: 'active' | 'missing' | 'revoked'
    }
  }
]
```

Why an array?
- One workspace may need repos from different GitHub orgs or personal accounts.
- Each installation represents a distinct GitHub App installation on a distinct account.

---

### 4.2 Project document (`projects`)

Task manager configuration is stored directly in the project document using a universal structure.

```ts
projects[<projectId>].taskManager = {
  type: 'github',                 // future: 'jira', 'linear', ...

  autoTaskEnabled: boolean,       // enables scheduled auto task creation
  taskThresholdTotalCount: number,

  assignAgent: boolean,           // if true: assign an agent to newly created tasks (for GitHub: Copilot)

  // runtime usage tracking for daily auto-task budget
  usage: {
    dayStartUtc: Date,            // UTC day boundary (e.g. 2026-01-17T00:00:00.000Z)
    autoTasksCreated: number      // how many auto-created tasks were created since dayStartUtc
  },

  connectedAt: Date,
  updatedAt: Date,

  config: {
    // typed by `type`

    // github:
    installationId: string,       // ⚠️ copy from workspace.integrations.github.installations — for worker optimization
    repoId: string | number,
    repoFullName: string,
    repoLanguage?: string
  }
}
```

> **Note:** `installationId` in project config is a **copy** of the installation id stored in `workspace.integrations.github.installations`. This allows the Worker to operate per-project without additional joins/lookups to the workspaces collection.

---

### 4.3 User document (`users`)

GitHub OAuth authorization data is stored at the **user level**. This allows any workspace the user belongs to to leverage their GitHub authorization for agent operations (e.g. Copilot assignment).

```ts
user.githubAuthorizations = [
  {
    githubUserId: number,
    githubLogin: string,

    refreshToken: string,
    refreshTokenExpiresAt: Date,

    tokenCreatedAt: Date,
    tokenLastValidatedAt: Date | null,

    status: 'active' | 'revoked'
  }
]
```

**Rules:**
- `accessToken` is **not** stored — it is obtained via `refreshToken` each time an action is needed on behalf of the user (e.g. Copilot assignment).
- GitHub may return a new `refreshToken` during refresh — it must be updated in the user document (token rotation).
- `delegatedUser` in project config is **removed**; the Worker finds a delegate by looking up any team member who has `user.githubAuthorizations` with `status: 'active'`.
---

### 4.4 Events collection (`events:<projectId>`)

Each Event may reference **one** external task via a universal structure.

```ts
events:<projectId>
{
  _id: ObjectId,
  groupHash: string,
  totalCount: number,

  taskManagerItem?: {
    type: 'github-issue',

    number: number,
    url: string,
    title: string,

    createdBy: 'auto' | 'manual',
    createdAt: Date,

    assignee: 'copilot' | null
  }
}
```

**Rules:**

- If `taskManagerItem` exists → a task already exists and must not be created again automatically.
- `assignee` is intentionally generic and task-manager-agnostic.

---

## 5. Automatic Task Creation

### 5.1 Scheduled worker

Auto task creation is handled by a **scheduled worker**, not during event ingestion.
Cron Manager is responsible for running the worker by schedule. See [Cron Manager](../cron-manager/README.md) for more details.

**Schedule example:**

- Runs once every **N minutes** (e.g. once per hour).

### 5.2 Rate limiting

To protect repositories from spam, Hawk enforces a hard limit:

- **No more than ****MAX\_AUTO\_TASKS\_PER\_DAY**** auto-created tasks per repository per day**

Suggested behavior:

- Manual actions (*Create an Issue*, *Fix with Copilot*) are **not** rate-limited in MVP (product decision).
- Only scheduled auto-creation is rate-limited.

> Day boundary: recommended to use **UTC** for consistency.

### 5.3 Worker algorithm

1. Select projects where:

   - `projects.taskManager` exists
   - `projects.taskManager.type === 'github'`
   - `projects.taskManager.autoTaskEnabled === true`

2. For each project:

   - read `connectedAt`
   - compute today’s UTC start (`dayStartUtc`)

3. Check daily budget for rate limiting:

- Use `projects.taskManager.usage` as the source of truth.

Algorithm per project (UTC day boundary):

1. Compute `dayStartUtc` for “today”.
2. If `usage.dayStartUtc` is missing or differs from `dayStartUtc`:
   - reset `usage = { dayStartUtc, autoTasksCreated: 0 }`.
3. If `usage.autoTasksCreated >= MAX_AUTO_TASKS_PER_DAY`:
   - skip auto-creation for this project until the next day.
4. When the worker decides to create an auto task, it must **atomically increment** `usage.autoTasksCreated` (with a guard that it is still `< MAX_AUTO_TASKS_PER_DAY`).
   - If the atomic increment fails (budget already exhausted by another worker run), skip creation.

4) If budget is available, scan `events:<projectId>` where:

   - `taskManagerItem` does **not** exist
   - event `timestamp` >= `connectedAt`
   - `totalCount >= taskThresholdTotalCount`

5) For each matching Event (until budget is exhausted):

   - create a GitHub Issue
   - write `taskManagerItem` into the Event document with `createdBy: 'auto'`

> Result: each qualifying error produces **exactly one** external task, even across multiple worker runs.

---

## 6. Manual Actions

### 6.1 Create an Issue (Event mutation)

Triggered from the Event page.

Rules:

- If `taskManagerItem` already exists → action is disabled.
- Otherwise:
  - create GitHub Issue
  - store `taskManagerItem.createdBy = 'manual'`

---

### 6.2 Fix with Copilot (Event mutation)

Triggered from the Event page.

Logic:

1. If `taskManagerItem` does not exist:

   - create Issue (manual)

2. If `projects.taskManager.assignAgent === true`:

   - attempt to assign Copilot
   - update:
     - `taskManagerItem.assignee = 'copilot'` (if successful)

3. If Copilot is unavailable:

   - Issue remains unassigned
   - no hard error, best-effort behavior

---

### 6.3 Disconnect Task Manager (Project mutation)

Triggered from Project Settings → **Task Manager Integration** page.

**Rules:**

- User must be workspace admin (enforced by `@requireAdmin` directive)
- If `taskManager` does not exist → action is disabled
- Otherwise:
  - Remove `taskManager` configuration from Project document
  - Update `updatedAt` timestamp
  - Return updated Project

**Behavior:**

- This action is irreversible (user must reconnect to restore integration)
- All auto task creation for this project stops immediately
- Existing `taskManagerItem` references in Events remain intact (historical data)

---

### 6.4 Update Task Manager Settings (Project mutation)

Triggered from Project Settings → **Task Manager Integration** page.

**Rules:**

- User must be workspace admin (enforced by `@requireAdmin` directive)
- Project must have `taskManager` configuration
- Input validation:
  - `autoTaskEnabled`: boolean
  - `taskThresholdTotalCount`: integer, min = 1
  - `assignAgent`: boolean

**Logic:**

1. Update `projects.taskManager.autoTaskEnabled`
2. Update `projects.taskManager.taskThresholdTotalCount`
3. Update `projects.taskManager.assignAgent`
4. Update `projects.taskManager.updatedAt`
5. Return updated Project

**Notes:**

- If `autoTaskEnabled` is set to `false`, scheduled worker will skip this project
- If `taskThresholdTotalCount` is changed, next worker run will use the new threshold
- `assignAgent` only affects newly created tasks (existing issues are not modified)

---

## 7. GitHub API Integration Details

### 7.1 Authentication Strategy

Hawk uses **two different authentication methods** for different operations:

1. **Installation Access Tokens** (GitHub App) — for creating issues
2. **User-to-Server OAuth Tokens** (User authorization) — for assigning Copilot

#### 7.1.1 Installation Access Token

GitHub App uses **installation access tokens** to authenticate API requests on behalf of an installed application.

**Token Lifecycle:**

- Installation access tokens are obtained by calling GitHub API: `POST /app/installations/{installation_id}/access_tokens`
- Each token is valid for **1 hour** from the time it's issued
- Tokens are **scoped** to the installation and repository permissions configured in the GitHub App
- Hawk must request a new token when the current one expires

**Token Usage:**

The `createInstallationToken(installationId)` method is called **internally** by `GitHubService` methods before making GitHub API requests:

1. **Before creating an Issue** (`createIssue` method):
   - Calls `createInstallationToken(installationId)` to get a valid token
   - Uses the token to authenticate `POST /repos/{owner}/{repo}/issues` request
   - Issues are created **on behalf of the GitHub App** (not the user)

**Implementation Notes:**

- GitHubService can implement token caching (store token + expiration time) to avoid unnecessary API calls
- If token is expired or missing, request a new one automatically
- Token creation requires:
  - GitHub App ID (`GITHUB_APP_ID`)
  - GitHub App Private Key (`GITHUB_PRIVATE_KEY`)
  - Installation ID (stored in `workspace.integrations.github.installations[]`; copied to `project.taskManager.config.installationId` for worker optimization)

**Token Request Flow:**

1. Create JWT token signed with private key (valid for 10 minutes)
2. Use JWT to authenticate request to `POST /app/installations/{installation_id}/access_tokens`
3. GitHub returns installation access token (valid for 1 hour)
4. Use installation access token for repository API calls

#### 7.1.2 User-to-Server OAuth Token

**User-to-server OAuth tokens** are required for assigning Copilot to issues, as Copilot assignment requires user-level permissions.

**Why User Tokens for Copilot Assignment:**

- GitHub Copilot agent assignment requires **user-level permissions** and cannot be performed using installation tokens alone
- The assignment must be done **on behalf of the user** who authorized the GitHub App

**Token Lifecycle:**

- User tokens are obtained through OAuth flow (during GitHub App installation or standalone OAuth)
- Only `refreshToken` is stored persistently (in `user.githubAuthorizations[]`) — `accessToken` is ephemeral
- `accessToken` is obtained via `refreshToken` each time an action is needed
- Tokens are automatically refreshed when they expire or become invalid (401 response)
- GitHub may rotate `refreshToken` during refresh — the new token must be saved

**Token Usage:**

1. **Before assigning Copilot** (`assignCopilot` method):
   - Find a delegate user — any team member with `user.githubAuthorizations` (`status: 'active'`)
   - Use `refreshToken` from `user.githubAuthorizations[]` to obtain an ephemeral `accessToken`
   - Use the `accessToken` to authenticate GraphQL mutation `addAssigneesToAssignable`
   - Copilot assignment is performed **on behalf of the authorized user**

**Token Refresh Flow:**

1. When a 401 error is received during Copilot assignment, the system attempts to refresh the token
2. Uses `refreshToken` from `user.githubAuthorizations[]` to obtain a new access token
3. Updates `refreshToken` (and `refreshTokenExpiresAt`) in the user document if GitHub returned a rotated token
4. Retries the original operation with the new access token

**OAuth Flow:**

1. User installs GitHub App with "Request user authorization (OAuth) during installation" enabled, OR user goes through standalone OAuth flow
2. GitHub redirects to `User authorization callback URL` with authorization code
3. Hawk exchanges the code for access token and refresh token
4. `refreshToken` is stored in `user.githubAuthorizations[]`; `accessToken` is used in-memory only

---

## 8. GitHub Issue Format (MVP)

**Title**

```
[Hawk] <error title>
```

**Body**

- Link to Hawk Event page
- totalCount
- firstSeen / lastSeen (if available)
- Stacktrace / top frames (trimmed)
- Technical marker:
  ```
  hawk_groupHash: <groupHash>
  ```

**Labels**

- `hawk:error`

---

## 9. API / Schema Changes (High-level)

### Workspace-level

- Add `integrations.github.installations[]` to Workspace document
- HTTP endpoints:
  - `GET /integration/github/connect?workspaceId=<workspaceId>` — initiate GitHub connection (checks for existing installations first)
  - `GET /integration/github/callback?state=<state>&installation_id=<installation_id>` — handle GitHub App installation callback
  - `GET /integration/github/oauth` — handle OAuth callback (user authorization)
  - `GET /integration/github/repositories?workspaceId=<workspaceId>` — list repositories for workspace installations

### Project-level

- Add `taskManager` configuration to Project (with `installationId` as a copy from workspace)
- Mutations (Project):
  - disconnectTaskManager
  - updateTaskManagerSettings

### User-level

- Add `githubAuthorizations[]` to User document

### Event-level

- Extend Event with `taskManagerItem`
- Mutations (Event):
  - createTaskForEvent
  - fixEventWithCopilot

---

## 10. GitHub Connection Flow

### 10.0 Prerequisites

We need to create a GitHub App with the following settings:
- **Permissions:**
  - Issues: Read, Write
  - Actions: Read, Write
  - Content: Read, Write
  - Pull Requests: Read, Write
  - Metadata: Read-only
- **User authorization callback URL:** `https://api.hawk.so/integration/github/oauth`
  - This URL is used for OAuth flow to obtain user-to-server tokens
- **Setup URL:** Leave empty (not used)
- **Request user authorization (OAuth) during installation:** ✅ **Enable this option**
  - This is required to obtain user-to-server OAuth tokens for Copilot assignment
  - Without this, only installation tokens will be available, which cannot assign Copilot

---

### 10.A First GitHub connection in workspace (no installations in W1)

Scenario: User clicks **Connect GitHub** in project P1-1 of workspace W1 and no GitHub installations exist in W1 yet.

1. UI → API: `GET /integration/github/connect?workspaceId=${workspaceId}`
2. API checks `workspace.integrations.github.installations` — empty
3. API redirects user to GitHub App install URL: `/apps/<slug>/installations/new?state=...`
4. User installs the GitHub App on their org/account and selects repositories
5. GitHub redirects to Setup URL / callback handler
6. API receives `installation_id`, queries GitHub for installation metadata (account login/type/id)
7. API saves a new entry in `workspace.integrations.github.installations[]`
8. API redirects back to Garage
9. UI → API: `GET /integration/github/repositories?workspaceId=${workspaceId}` (list available repos via GitHub API)
10. User selects a repository from the picker
11. UI → API: `PUT /integration/github/repository?projectId=${projectId}` (or GraphQL mutation)
12. API saves in `projects.P1-1.taskManager.config`:
    - `repoId`, `repoFullName`, `repoLanguage`
    - `installationId` (copy from workspace)
    - `connectedAt`, `updatedAt`

---

### 10.B Another project in the same workspace (installations already exist in W1)

Scenario: User opens Task Manager settings for project P1-2 in workspace W1. GitHub App is already installed in W1.

> **UI change:** if `workspace.integrations.github.installations.length > 0`, show **Repo Picker** directly instead of "Connect GitHub" button.

1. UI detects existing installations in the workspace
2. UI → API: `GET /integration/github/repositories?workspaceId=${workspaceId}` (repos for the chosen installation)
3. UI opens Repo Picker immediately
4. User selects a repository
5. UI → API: `PUT /integration/github/repository?projectId=${projectId}`
6. Project P1-2 is saved with repo binding + `installationId` (copy)

> No GitHub install screen is needed or shown.

---

### 10.C Another workspace (W2)

Scenario: User opens Task Manager settings for project P2-1 in workspace W2.

**Scenario C.1: W2 has no installations yet**

1. UI → API: `GET /integration/github/connect?workspaceId=${workspaceId}` for W2
2. API checks W2 — no installations
3. API checks if the current user has `user.githubAuthorizations` (OAuth):
   - **If OAuth exists:** API calls GitHub API `GET /user/installations` using the user's OAuth token to discover existing installations
   - **If OAuth is missing:** API redirects user to GitHub OAuth (not app install), obtains OAuth, then calls `GET /user/installations`
4. Branching:
   - **If installations are found** (user already installed the app on some org/account):
     1. User selects the installation/account (if multiple)
     2. API saves the selected installation in `workspace.integrations.github.installations[]` (W2)
     3. Repo Picker opens → bind repo in P2-1
   - **If no installations found** (app not installed anywhere):
     1. User is redirected to GitHub App install page
     2. After install, GitHub calls Setup URL
     3. API receives `installationId`, saves installation in W2
     4. Repo Picker opens → bind repo in P2-1

**Scenario C.2: W2 already has installations**

Same as flow B: Repo Picker → bind.

---

### 10.D Worker: auto-create Issue

1. Worker selects projects where:
   - `taskManager.type === 'github'`
   - `autoTaskEnabled === true`
   - repo is bound (`repoFullName` exists)
2. Checks `usage.autoTasksCreated` vs `MAX_AUTO_TASKS_PER_DAY` (UTC day boundary)
3. Finds events matching conditions:
   - `taskManagerItem` does not exist
   - `totalCount >= taskThresholdTotalCount`
   - event timestamp >= `connectedAt`
4. Obtains installation token from the project's `installationId` (which is a copy from workspace)
5. Creates GitHub Issue via installation token (on behalf of GitHub App)
6. Writes `taskManagerItem` into event document (`createdBy: 'auto'`)
7. Atomically increments `project.taskManager.usage.autoTasksCreated`

---

### 10.E Worker: auto-assign Copilot

> This flow is a continuation of 10.D.

1. Worker checks `assignAgent === true` in project config
2. Finds a delegate — any team member with `user.githubAuthorizations` where `status: 'active'`
3. Takes `refreshToken` from `user.githubAuthorizations[]`
4. Refreshes → obtains ephemeral `accessToken` (in memory only)
5. Calls GitHub API to assign agent (Copilot) to the issue using the user's access token
6. Updates `event.taskManagerItem.assignee = 'copilot'` (best-effort)

---

### 10.F API: manual create Issue (button on Event page)

1. UI → API: `Event.createTaskForEvent(eventId)`
2. API checks: repo is bound, `taskManagerItem` does not exist
3. Gets installation token from project's `installationId`
4. Creates issue via installation token
5. Writes `taskManagerItem` with `createdBy: 'manual'`
6. Returns issue link/number

---

### 10.G API: manual assign Copilot ("Fix with Copilot" button)

1. UI → API: `Event.fixEventWithCopilot(eventId)`
2. If no issue exists → creates one first (as in 10.F)
3. Checks if the current user (or a delegate) has `user.githubAuthorizations`:
   - If missing → returns `"need authorization"` with OAuth link
4. Refreshes token → obtains ephemeral access token
5. Assigns Copilot to the issue
6. Updates `taskManagerItem.assignee = 'copilot'`

---

### 10.H Edit installation (grant access to more repos)

Scenario: The GitHub App was installed with access to only one repo; user needs to add another.

1. In Repo Picker the needed repo is missing
2. Hawk shows CTA: **Grant access to more repositories**
3. CTA links to: `https://github.com/apps/<slug>/installations/<installation_id>`
4. User adds repositories in GitHub settings (Only selected repositories → select more)
5. Returns to Hawk and clicks **Refresh repositories**
6. UI → API: `GET /integration/github/repositories` again — returns updated list
7. User selects the new repo → bind to project

---

## 11. GitHub Webhooks

GitHub App sends webhook events to Hawk API for tracking installation changes.

### 11.1 Webhook Endpoint

**Endpoint:** `POST /integration/github/webhook`

**Authentication:** 
- GitHub signs webhook payloads using HMAC SHA-256
- Signature is provided in `X-Hub-Signature-256` header
- Webhook secret must match `GITHUB_WEBHOOK_SECRET` environment variable

### 11.2 Supported Events

#### 11.2.1 `installation.deleted`

Triggered when GitHub App installation is deleted from a repository or organization.

**Handler Logic:**

1. Receive webhook payload with `action: 'deleted'` and `installation.id`
2. Find all workspaces where `integrations.github.installations[]` contains the matching `installationId`
3. Remove the installation entry from `workspace.integrations.github.installations[]`
4. Find all projects where `taskManager.config.installationId` matches the deleted installation ID
5. Remove `taskManager` configuration from these projects
6. Log the removal for audit purposes

**Result:** 
- Workspace loses the installation entry
- Projects that used this installation lose their GitHub integration configuration
- Auto task creation stops for these projects
- Existing `taskManagerItem` references in Events remain intact (historical data)

**Other Events:**

- `installation.created`, `installation.suspend`, etc. are logged for monitoring but don't trigger automatic actions in MVP

---

## 12. Non-Goals (for this iteration)

- PR tracking / merge detection
- Auto-closing tasks
- Multiple task manager implementations (only GitHub supported, schema-ready for others)

---

## 13. Acceptance Criteria

- Task Manager integration configured per Project
- Scheduled worker creates GitHub Issues based on `totalCount`
- Each Event can have **only one** Task Manager Item
- Manual and automatic flows share the same storage model
- Event page shows clear actions and links
- Architecture is extensible for Jira / other systems

---



