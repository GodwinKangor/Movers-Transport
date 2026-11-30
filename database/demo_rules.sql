-- Movers Transport - "try to break it" demo
-- ------------------------------------------------------------------
-- Runs a series of valid and invalid writes so you can watch the
-- triggers enforce the business rules. Everything runs inside one
-- transaction that is rolled back at the end, so the database is
-- left exactly as it was.
--
-- With Docker:
--   docker compose exec db sh -c "mysql --force --unbuffered -t -umovers -pmovers_pass movers_transport < /demo/demo_rules.sql"
-- Without Docker:
--   mysql --force --unbuffered -t -u root -p movers_transport < database/demo_rules.sql
--
-- --force keeps going after each rejected statement; the expected
-- ERROR 1644 (45000) lines are the triggers doing their job.
-- ------------------------------------------------------------------

USE movers_transport;
START TRANSACTION;

-- ==================================================================
SELECT '1. Pickup date must be at least 3 days out  (expect ERROR)' AS step;
INSERT INTO Trip (vehicle_id, driver_id, customer_farmer_id, origin, destination,
                  distance_km, trip_date, delivery_date, cargo_type, load_weight,
                  base_rate, transport_cost, tax_amount, total_cost)
VALUES (4, 1, 1, 'North Valley Farm', 'Central Market', 40, CURRENT_DATE + INTERVAL 1 DAY,
        CURRENT_DATE + INTERVAL 1 DAY, 'Tomatoes', 1000, 0.75, 0, 0, 0);

-- ==================================================================
SELECT '2. Small-scale farmers must book through a group  (expect ERROR)' AS step;
INSERT INTO Trip (vehicle_id, driver_id, customer_farmer_id, origin, destination,
                  distance_km, trip_date, delivery_date, cargo_type, load_weight,
                  base_rate, transport_cost, tax_amount, total_cost)
VALUES (4, 1, 2, 'East Ridge Farm', 'Central Market', 30, CURRENT_DATE + INTERVAL 7 DAY,
        CURRENT_DATE + INTERVAL 7 DAY, 'Beans', 500, 0.75, 0, 0, 0);

-- ==================================================================
SELECT '3. Only the group chair can request a group trip  (expect ERROR)' AS step;
INSERT INTO Trip (vehicle_id, driver_id, customer_group_id, requested_by_farmer_id, origin,
                  destination, distance_km, trip_date, delivery_date, cargo_type,
                  load_weight, base_rate, transport_cost, tax_amount, total_cost)
VALUES (5, 2, 1, 3, 'Riverbend Store', 'Metro Depot', 88, CURRENT_DATE + INTERVAL 7 DAY,
        CURRENT_DATE + INTERVAL 7 DAY, 'Fertilizer', 4500, 0.62, 0, 0, 0);

-- ==================================================================
SELECT '4. Load cannot exceed vehicle capacity (1,500 kg pickup)  (expect ERROR)' AS step;
INSERT INTO Trip (vehicle_id, driver_id, customer_farmer_id, origin, destination,
                  distance_km, trip_date, delivery_date, cargo_type, load_weight,
                  base_rate, transport_cost, tax_amount, total_cost)
VALUES (4, 1, 1, 'North Valley Farm', 'Central Market', 40, CURRENT_DATE + INTERVAL 7 DAY,
        CURRENT_DATE + INTERVAL 7 DAY, 'Tomatoes', 2000, 0.75, 0, 0, 0);

-- ==================================================================
SELECT '5. Trip driver must match the vehicle''s assigned driver  (expect ERROR)' AS step;
INSERT INTO Trip (vehicle_id, driver_id, customer_farmer_id, origin, destination,
                  distance_km, trip_date, delivery_date, cargo_type, load_weight,
                  base_rate, transport_cost, tax_amount, total_cost)
VALUES (4, 2, 1, 'North Valley Farm', 'Central Market', 40, CURRENT_DATE + INTERVAL 7 DAY,
        CURRENT_DATE + INTERVAL 7 DAY, 'Tomatoes', 1000, 0.75, 0, 0, 0);

-- ==================================================================
SELECT '6. A valid trip: costs are passed in as 0 and calculated by the trigger' AS step;
INSERT INTO Trip (vehicle_id, driver_id, customer_farmer_id, origin, destination,
                  distance_km, trip_date, delivery_date, cargo_type, load_weight,
                  base_rate, transport_cost, tax_amount, total_cost)
VALUES (4, 1, 1, 'North Valley Farm', 'Central Market', 40, CURRENT_DATE + INTERVAL 7 DAY,
        CURRENT_DATE + INTERVAL 7 DAY, 'Tomatoes', 1000, 0.75, 0, 0, 0);
SET @trip := LAST_INSERT_ID();

SELECT trip_id, distance_km, load_weight, base_rate,
       transport_cost, tax_amount, total_cost, trip_status
FROM Trip WHERE trip_id = @trip;

-- ==================================================================
SELECT '7. Status can''t skip from scheduled to completed  (expect ERROR)' AS step;
UPDATE Trip SET trip_status = 'completed' WHERE trip_id = @trip;

-- ==================================================================
SELECT '8. Starting the trip puts the vehicle in transit' AS step;
UPDATE Trip SET trip_status = 'in_progress' WHERE trip_id = @trip;
SELECT t.trip_id, t.trip_status, v.plate_number, v.status AS vehicle_status
FROM Trip t JOIN Vehicle v ON v.vehicle_id = t.vehicle_id WHERE t.trip_id = @trip;

SELECT '   ...and completing it frees the vehicle again' AS step;
UPDATE Trip SET trip_status = 'completed' WHERE trip_id = @trip;
SELECT t.trip_id, t.trip_status, v.plate_number, v.status AS vehicle_status
FROM Trip t JOIN Vehicle v ON v.vehicle_id = t.vehicle_id WHERE t.trip_id = @trip;

-- ==================================================================
SELECT '9. Completed trips are final  (expect ERROR)' AS step;
UPDATE Trip SET trip_status = 'scheduled' WHERE trip_id = @trip;

-- ==================================================================
SELECT '10. Every change above was written to the audit log by triggers' AS step;
SELECT action_type, record_id, description
FROM AuditLog WHERE table_name = 'Trip' AND record_id = @trip ORDER BY audit_id;

-- ==================================================================
SELECT '11. Driver discipline: Miriam (driver 2) already has 2 surcharge offences' AS step;
SELECT * FROM DriverDisciplineSummary WHERE driver_id = 2;

SELECT '    A 3rd surcharge offence triggers an automatic warning letter' AS step;
INSERT INTO Offence (driver_id, offence_date, offence_type, surcharge_amount)
VALUES (2, CURRENT_DATE, 'Speeding', 25.00);
SELECT * FROM DriverDisciplineSummary WHERE driver_id = 2;

SELECT '    Any offence after a warning = 14-day suspension, and her truck is unassigned' AS step;
INSERT INTO Offence (driver_id, offence_date, offence_type, surcharge_amount)
VALUES (2, CURRENT_DATE, 'Overloading', 40.00);
SELECT * FROM DriverDisciplineSummary WHERE driver_id = 2;
SELECT plate_number, status, assigned_driver_id FROM Vehicle WHERE vehicle_id = 5;

-- ==================================================================
SELECT '12. Large-scale farmers cannot join farmer groups  (expect ERROR)' AS step;
INSERT INTO GroupMembership (group_id, farmer_id, role) VALUES (1, 1, 'member');

-- ==================================================================
ROLLBACK;
SELECT 'Done. Transaction rolled back; the database is unchanged.' AS step;
