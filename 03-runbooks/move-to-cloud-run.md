# Runbook: move the backend from Render to Google Cloud Run

Use this to run all 20 `aivorah-*-service` backends on Google Cloud Run instead of Render. Nothing else moves. The frontend stays on Vercel, the database on Supabase and auth on Firebase.

**Why:** on 2026-12-12 Render suspended every service. Each one answered `503 Service Suspended`, and Render had already suspended an account for billing on 2026-09-18. With Cloud Run, the backend no longer depends on one Render account.

**How the switch works**
- Cloud Run gives every service a fixed address: `https://aivorah-<name>-service-<project-number>.asia-south1.run.app`.
- The frontend picks Cloud Run when the Vercel env var `EXPO_PUBLIC_GCP_PROJECT_NUMBER` is set (`aivorah-frontend/src/config/cloudRun.ts`). If it's not set, the frontend keeps the Render addresses.
- So moving over is one Vercel setting. Removing it again is the rollback.

| Piece | Where |
|---|---|
| Deploy script | [cloud-run/deploy-cloud-run.ps1](cloud-run/deploy-cloud-run.ps1) (PowerShell, Windows) |
| Each service's env vars | `%USERPROFILE%\aivorah-cloud-run-env\aivorah-<name>-service.env`: on your PC only, never in git |
| Region | `asia-south1` (Mumbai) |
| Chrome for Word uploads | `aivorah-assignments-service/Dockerfile` |

## 1. One-time setup (owner of the Google account)
1. Create a Google Cloud project at console.cloud.google.com, for example `aivorah-prod`, and **link a billing account**. Cloud Run's free tier covers light use, but billing must be switched on.
2. Install the Google Cloud CLI from cloud.google.com/sdk, then sign in:
   ```powershell
   gcloud auth login
   ```
3. Switch on the services the deploy needs. This is a one-time step:
   ```powershell
   .\03-runbooks\cloud-run\deploy-cloud-run.ps1 -ProjectId aivorah-prod -Setup
   ```
4. Set a **budget alert**: Billing → Budgets & alerts, for example ₹2,000 a month with emails at 50/90/100 %.

## 2. Copy each service's environment variables
For each of the 20 services: Render → the service → **Environment**. The values can usually still be read while the service is suspended. Copy every variable into `%USERPROFILE%\aivorah-cloud-run-env\aivorah-<name>-service.env`, one `KEY=value` per line, the same format as `.env.example`.
- Leave out `PORT`. Cloud Run sets it, and the script removes it anyway.
- Leave out `AUTH_SERVICE_URL`, `AI_COACH_SERVICE_URL`, `LEARNING_PATHS_SERVICE_URL`, `LEARNING_PATHS_SERVER_URL` and `WORLD_AND_YOU_SERVICE_URL`. The script sets them to the Cloud Run addresses.
- `FIREBASE_SERVICE_ACCOUNT_B64` must stay base64, on one line.
- If Render shows nothing, rebuild the file from the service's `.env.example` and the keys in [02-access/access-inventory.md](../02-access/access-inventory.md).

The script warns about any `.env.example` key missing from a file, so a forgotten key shows up before users find it.

## 3. Deploy
First merge the `aivorah-assignments-service` PR that adds the `Dockerfile`, or deploy that one service from its branch with `-Branch`. Then:
```powershell
.\03-runbooks\cloud-run\deploy-cloud-run.ps1 -ProjectId aivorah-prod
```
- The script clones each repo's **default branch from GitHub (aivorah01)**, so local branches and unsaved edits are never shipped.
- Each service takes 2–5 minutes to build, so the first full run takes about an hour. To redo one or a few: `-Services auth,profile`.
- At the end it prints a table: Deploy `ok (<commit>)` and Health `200` for every service. If one failed, check Cloud Run → the service → **Logs**. The usual cause is a missing env var.

## 4. Switch the frontend
1. Merge the `aivorah-frontend` PR that adds `src/config/cloudRun.ts`. On its own it changes nothing.
2. Go to Vercel → aivorah-frontend → Settings → **Environment Variables**. Add `EXPO_PUBLIC_GCP_PROJECT_NUMBER` = the number the script printed, for **Production**. Add it to Preview too if previews should use Cloud Run.
3. **Redeploy** production. `EXPO_PUBLIC_*` values are baked in at build time, so saving the variable alone does nothing.
4. For phone builds (EAS), set the same variable in the EAS environment before the next build. Phones already installed keep calling Render until they update.

## 5. Check it worked
- In the app (Vercel production), sign in as each demo persona. Open the dashboard, Learning Paths, Assignments (upload a Word file: this tests Chrome), Messages (send one: this tests WebSockets) and Attendance.
- In the browser's network tab, calls should go to `*.run.app` and return 200, not 401. A 401 means the sign-in token is not being sent; see `src/services/authFetch.ts`.
- Run `.\03-runbooks\cloud-run\deploy-cloud-run.ps1 -ProjectId aivorah-prod -CheckOnly` and confirm all 20 show `200`.

## Undo (roll back)
- **Back to Render:** delete `EXPO_PUBLIC_GCP_PROJECT_NUMBER` in Vercel and redeploy. This only helps while the Render services are running again.
- **One bad Cloud Run release:** Cloud Run → the service → **Revisions** → the previous one → **Manage traffic** → 100 %.

## After the move
- **Day-to-day deploys:** until auto-deploy is set up, run the script for the service after merging, for example `-Services auth`. To deploy on every merge like Render did, add a Cloud Build trigger per repo (Cloud Build → Triggers → Connect repository → aivorah01) that runs `gcloud run deploy --source .`.
- **Secrets:** env vars are visible to anyone with access to the project. Moving keys into Secret Manager (`--set-secrets`) is the next step.
- Update [deploy-backend-service.md](deploy-backend-service.md), [service-down.md](service-down.md) and `01-overview/system-overview.md` once Render is switched off.

## Gotchas
- **Cold starts:** services scale to zero when idle, and the first call takes a few seconds, faster than Render's 30–60 s. The app's keep-warm pings (`roleServices.ts`) keep them up while someone is using it. `--min-instances 1` on auth and learning-paths removes the wait, at a small monthly cost.
- **Background timers:**
  - assignments and learning-paths drain a job queue every 4 s. They deploy with `--no-cpu-throttling` so that work continues between requests. Those two cost a little more.
  - school-admin's scheduled-announcement sweep and world-and-you's daily prewarm only run while their instance is up, the same as on Render's free plan.
- **Messages** keeps WebSocket connections in memory, so it is capped at **1 instance**. Do not raise it without moving the connection list to a shared store, or users on other instances stop getting live messages.
- `aivorah-current-affairs-service` is not deployed. Its API lives in world-and-you.
