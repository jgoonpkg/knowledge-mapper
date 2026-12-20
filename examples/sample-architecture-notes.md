# Atlas Field Research — Sample Notes

Drop this file into **Document Studio** (or drag it onto the window) to test entity extraction, interactive graph exploration, and deterministic evidence traces with zero local AI setup.

## Team & Roles

Maya Lin leads the Atlas Field Research team in Seattle.
David Park manages the Sensor Array hardware and calibration schedule.
Elena Ortiz built the Data Pipeline using Rust and SQLite.
Samira Patel maintains the Archive Index and handles peer review.

## Core Systems

The Sensor Array records hourly river temperature and turbidity readings.
The Sensor Array sends raw telemetry to the Data Pipeline over LoRaWAN.
The Data Pipeline validates incoming packets and stores clean records in SQLite.
The Archive Index reads weekly snapshots from SQLite for offline lookup.
The Archive Index produces deterministic citations for every published report.

## 2026 Field Season

North Basin Station replaced its thermistor probe on March 14, 2026.
South Basin Station added solar backup batteries to survive five cloudy days.
Maya Lin approved the Quarterly Calibration Checklist on April 2, 2026.
Elena Ortiz added checksum verification to the Data Pipeline after a packet drop incident.
David Park scheduled the Autumn Maintenance Audit for October 10, 2026.

## Try These Queries

- `Sensor Array`
- `Data Pipeline`
- `Archive Index`
- `Who built the Data Pipeline?`
- `What did South Basin Station add?`
