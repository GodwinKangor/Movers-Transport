# Movers Transport

A transport-management system for agricultural haulage, built with **MySQL 8** and **Flask**. Farmers book trips. Operations staff run the fleet, drivers and loaders. Accountants track payments, and HR handles driver discipline.

Most of the interesting logic lives in the **database**, not the app. Ten triggers validate bookings, calculate costs, move trips through their lifecycle, keep vehicle status in sync, apply a three-strike discipline policy and write an audit trail. Seven views give each role its own read model. If the Flask app sends a bad write, MySQL refuses it.

```bash
docker compose up --build        # MySQL + schema + seed data + triggers + app
open http://localhost:5001       # log in as test.ops / password123
```

---

## Contents

- [Data model](#data-model)
- [Business rules enforced in SQL](#business-rules-enforced-in-sql)
- [Try to break it](#try-to-break-it)
- [Role-based views](#role-based-views)
- [The app](#the-app)
- [Running it](#running-it)
- [Project layout](#project-layout)

---

## Data model

17 tables in four areas: fleet and staff, farmers and groups, trip operations, and driver discipline.

```mermaid
erDiagram
    Driver ||--o| Vehicle : "assigned to"
    Driver ||--o{ Trip : drives
    Vehicle ||--o{ Trip : "used on"
    Farmer ||--o{ Trip : "books (large-scale)"
    FarmerGroup ||--o{ Trip : "books (small-scale)"
    Farmer ||--o{ GroupMembership : joins
    FarmerGroup ||--o{ GroupMembership : has
    Trip ||--o{ TripLoader : staffed
    Loader ||--o{ TripLoader : works
    Trip ||--o| Payment : "paid by"
    Trip ||--o{ TripReview : reviewed
    Vehicle ||--o{ FuelRecord : fuels
    Vehicle ||--o{ ServiceRecord : serviced
    Driver ||--o{ Offence : commits
    Driver ||--o{ WarningLetter : receives
    Driver ||--o{ Suspension : serves
    Farmer |o--o| AppUser : "logs in as"
    Driver |o--o| AppUser : "logs in as"

    Trip {
        int trip_id PK
        int vehicle_id FK
        int driver_id FK
        int customer_farmer_id FK
        int customer_group_id FK
        date trip_date
        decimal load_weight
        decimal total_cost "set by trigger"
        enum trip_status
    }
    Vehicle {
        int vehicle_id PK
        decimal load_capacity
        enum status "kept in sync by trigger"
        int assigned_driver_id FK
    }
    Driver {
        int driver_id PK
        enum status "active / suspended / terminated"
    }
```

`AuditLog` deliberately has no foreign keys, so its history survives when the source rows are deleted.

Design choices worth noting:

- **A trip has exactly one customer source.** Either `customer_farmer_id` (a large-scale farmer) or `customer_group_id` (a cooperative of small-scale farmers) is set, never both. A `CHECK` constraint and a trigger enforce this together.
- **One driver per vehicle** is a `UNIQUE` key on `Vehicle.assigned_driver_id`.
- **Reviews target a driver or a loader, not both.** A `CHECK` constraint ties `target_type` to whichever ID column is filled in.
- **Money columns are `DECIMAL`**, never `FLOAT`. Indexes cover the common lookups: trips by driver, vehicle and date, and offences and suspensions by driver and date.

Full DDL: [database/schema.sql](database/schema.sql)

---

## Business rules enforced in SQL

All of these live in [database/triggers.sql](database/triggers.sql). They run no matter what writes to the database: the app, a script, or someone typing in a MySQL shell.

### Booking validation, cost calculation and lifecycle

| Rule | Trigger |
|---|---|
| Pickup must be at least 3 days away, and delivery can't come before pickup | `trips_before_insert_rules` |
| Small-scale farmers must book through a group. A group needs at least 5 members, and only its **chair** can book | `trips_before_insert_rules` |
| Load can't exceed the vehicle's capacity. The vehicle must be `available` and the driver `active` | `trips_before_insert_rules` |
| The trip's driver must be the vehicle's assigned driver | `trips_before_insert_rules` / `_update_` |
| Cost is calculated, never trusted from the client: `distance × weight × rate`, plus 20% tax | `trips_before_insert_rules` / `_update_` |
| Status only moves `scheduled → in_progress → completed`, or to `cancelled`. Completed and cancelled trips are final | `trips_before_update_rules` |
| Starting a trip sets the vehicle to `in_transit`. Completing or cancelling it frees the vehicle | `trips_after_update_vehicle_status` |
| Only small-scale farmers can join groups | `group_memberships_before_insert_small_farmers` |

Calculating the cost inside the trigger means a client can't send its own price:

```sql
SET NEW.transport_cost = ROUND(NEW.base_rate * NEW.distance_km * NEW.load_weight, 2);
SET NEW.tax_amount     = ROUND(NEW.transport_cost * 0.20, 2);
SET NEW.total_cost     = ROUND(NEW.transport_cost + NEW.tax_amount, 2);
```

### Driver discipline policy

Inserting an `Offence` row is all HR has to do. Triggers handle what follows:

```mermaid
flowchart LR
    O[Offence recorded] --> Q{Already has a<br/>warning letter?}
    Q -- "No, and this is the 3rd surcharge" --> W[Warning letter issued]
    Q -- Yes --> S[14-day suspension<br/>driver suspended]
    S --> T{2+ suspensions<br/>in 6 months?}
    T -- Yes --> X[Driver terminated<br/>can no longer log in]
    S --> V[Their vehicle is unassigned<br/>and set to available]
```

That's two triggers chained together. `offences_after_insert_discipline_policy` updates `Driver.status`, and that update fires `driver_after_update_suspend_vehicle`, which frees the vehicle.

### Audit trail

Four write-only triggers record trip creation, trip status changes, payments and loader removals in `AuditLog`. They only insert rows, so they never change the business data.

### What the app enforces instead

Some rules need data from several rows, or the auto-assignment logic, so they live in [Frontend/app.py](Frontend/app.py):

- Minimum loaders by weight: 1 up to 1,000 kg, 2 up to 4,000 kg, and 3 above that
- No double-booking vehicles, drivers or loaders on overlapping dates
- Auto-assigning an available vehicle, driver and loaders to farmer requests
- Payments can't exceed the balance due or be made on cancelled trips

---

## Try to break it

[database/demo_rules.sql](database/demo_rules.sql) runs a series of valid and invalid writes so you can watch each rule fire. It runs inside a single transaction that's rolled back at the end, so the data doesn't change.

```bash
docker compose exec db sh -c \
  "mysql --force --unbuffered -t -umovers -pmovers_pass movers_transport < /demo/demo_rules.sql"
```

You should see each bad write rejected with an error message from the trigger. For example:

```
1. Pickup date must be at least 3 days out
ERROR 1644 (45000): Pickup date must be at least 3 days from today

3. Only the group chair can request a group trip
ERROR 1644 (45000): Only the group chair can request transport for a farmer group

4. Load cannot exceed vehicle capacity (1,500 kg pickup)
ERROR 1644 (45000): Trip load exceeds vehicle capacity
```

You'll also see a valid trip get its cost calculated, the vehicle move to `in_transit` and back, the audit log fill in, and a driver go from 2 offences to a warning to a suspension, with her truck unassigned automatically.

---

## Role-based views

Each role reads from a view shaped for its job, so the app never builds these joins itself.

| View | For | What it shows |
|---|---|---|
| `TripFinancialSummary` | Everyone | Cost, tax, amount paid and balance due per trip |
| `AccountantReceivablesView` | Accountant | Receivables with payment method and date |
| `FarmerCustomerTripView` | Farmer | Their trips, showing the farmer's name or the group's name |
| `OperationsTripManifestView` | Ops manager | Customer, driver, plate and loader count per trip |
| `DriverTripAssignmentView` | Driver | Their assignments and vehicle |
| `DriverDisciplineSummary` / `HRDriverDisciplineView` | HR | Offence, warning and suspension counts per driver |

---

## The app

A Flask API ([Frontend/app.py](Frontend/app.py)) with a single-page frontend. It has six roles, each with its own dashboard:

- **System admin:** everything, including terminating drivers and loaders
- **Ops manager:** trips, fleet, staff onboarding and pay rates
- **Accountant:** payments, including partial payments, and receivables
- **HR manager:** offences, warnings and suspensions
- **Driver:** assignments, their vehicle, service records and discipline history
- **Farmer:** self-signup, joining or starting a group, booking trips, and reviewing drivers and loaders

Passwords are hashed with Werkzeug's scrypt. Terminated drivers are blocked from logging in.

### Demo accounts

Every `test.*` account uses the password `password123`:

| Username | Role |
|---|---|
| `test.admin` | System admin |
| `test.ops` | Ops manager |
| `test.accountant` | Accountant |
| `test.hr` | HR manager |
| `test.driver` | Driver (Daniel Kofi) |
| `test.farmer` | Farmer (Amina Mensah, large-scale) |

On the sign-in screen, click a role under **Try a demo account** to log in with one click.

### Demo mode

When `MOVERS_DEMO_MODE=1` (set in Docker Compose and on the live demo), visitors can change anything, including terminating staff and deleting trips, without breaking the demo:

- A **Reset demo data** button rebuilds the database from the SQL files (`schema.sql` → `seed.sql` → `triggers.sql`). After one reset there's a 60-second cooldown.
- A [GitHub Action](.github/workflows/reset-demo.yml) does the same every night at 06:00 UTC, using a secret token.
- Before dropping anything, the reset checks that the account can create triggers. If it can't, nothing changes, so the database is never left with data but no business rules.

---

## Running it

### With Docker (recommended)

```bash
docker compose up --build
```

- App: http://localhost:5001 (health check at `/api/health`)
- MySQL: `localhost:3307`, user `movers`, password `movers_pass`

The database is built on first start. Docker runs `schema.sql`, then `seed.sql`, then `triggers.sql`, in that order. To reset to the seed data:

```bash
docker compose down -v && docker compose up --build
```

> **Why that order?** The trip trigger rejects pickup dates less than 3 days away, and the seed data includes past trips. Loading the data before creating the triggers avoids those errors.

### Without Docker

You need Python 3.10+ and MySQL 8.

1. Load the SQL, in order:
   ```bash
   mysql -u root -p < database/schema.sql
   mysql -u root -p < database/seed.sql
   mysql -u root -p < database/triggers.sql
   ```
2. Install the Python packages:
   ```bash
   pip install -r Frontend/requirements.txt
   ```
3. Create `Frontend/.env`. **Don't commit it**, because it holds secrets:
   ```env
   MOVERS_DB_HOST=127.0.0.1
   MOVERS_DB_PORT=3306
   MOVERS_DB_USER=root
   MOVERS_DB_PASSWORD=your_mysql_password
   MOVERS_DB_NAME=movers_transport
   MOVERS_SECRET_KEY=change-this-to-a-long-random-secret
   MOVERS_BASE_RATE=0.75
   MOVERS_DEMO_USERNAME=admin
   MOVERS_DEMO_PASSWORD=password
   PORT=5001
   ```
4. Start the app:
   ```bash
   cd Frontend && python app.py
   ```
   Then open http://127.0.0.1:5001 in your browser. Go through Flask rather than opening `frontend.html` directly, or the API calls won't work.

### Deploying (Render + Aiven, free)

The live demo runs the Docker image on [Render](https://render.com)'s free plan, using [render.yaml](render.yaml). MySQL is hosted on [Aiven](https://aiven.io)'s free plan.

1. **Aiven:** create a free MySQL service. Under **Advanced configuration**, turn on `log_bin_trust_function_creators`. Without it the app's database user can't create triggers. Note the host, port, user and password, and download the CA certificate.
2. **Render:** go to **New → Blueprint** and choose this repo. Fill in the `MOVERS_DB_*` values from Aiven, and paste the full CA certificate text into `MOVERS_DB_SSL_CA`. The secret key, reset token and demo password are generated for you.
3. **Load the data:** add the repository secrets `DEMO_URL` (the Render URL) and `DEMO_RESET_TOKEN` (`MOVERS_RESET_TOKEN` from Render). Then run **Actions → Reset demo data → Run workflow**. The same workflow then runs every night.

The free Render plan sleeps after 15 minutes without traffic, so the first visit after that takes about 30 seconds.

---

## Project layout

```
database/
  schema.sql        17 tables, constraints, indexes, 7 views
  seed.sql          sample data and demo accounts
  triggers.sql      10 business-rule and audit triggers
  demo_rules.sql    "try to break it" walkthrough (rolled back)
Frontend/
  app.py            Flask API: auth, roles, auto-assignment, payments
  demo_reset.py     rebuilds the database from database/*.sql (demo mode)
  frontend.html     single-page UI
  frontend_app.js
  frontend_styles.css
  Dockerfile        built from the repo root so it can include database/
.github/workflows/
  reset-demo.yml    nightly demo reset
docker-compose.yml
render.yaml         Render deployment blueprint
```

Originally built as a CS 61 (Database Systems) project.
