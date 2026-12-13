
# Operational Recommendations and Pilot Evaluation Framework

**Project:** Where and When Do Divvy Stations Run Out?  
**Prepared by:** Varun Nair Rajeev  
**Course:** ADSP Cloud-Native Data Engineering, University of Chicago  

---

## 1. Objective

The existing data pipeline identifies where and when Divvy stations experience stockouts and predicts which stations are most likely to run empty or full.

This document extends the project's findings into an operational decision-making framework for Lyft's Divvy operations team. The objective is to translate predictive analytics into actionable rebalancing decisions that improve bike availability, reduce operational inefficiencies, and minimize lost ride opportunities.

## 2. Business Case

The project's analysis identified several opportunities to improve Divvy's rebalancing strategy:

| Finding | Operational Implication |
|---|---|
| 44,255 stockouts lasting at least five minutes were observed over approximately six weeks. | Station availability represents a recurring service reliability problem. |
| 490 repeat-stockout stations account for 66% of total empty time. | Targeted interventions may be more effective than distributing resources evenly across the network. |
| Only 9.5% of detected rebalancing movements ended a stockout. | There is an opportunity to better align crew movements with station needs, although detected movements are an incomplete measure of actual operations. |
| The model's top 25 stations capture approximately 43% of next-hour new stockouts, compared with 19% using historical station patterns. | Predictive prioritization could improve how limited rebalancing resources are allocated. |
| Stations near the L experience recurring morning and evening inventory imbalances. | Crew scheduling can incorporate predictable commuter demand patterns. |

These findings support transitioning from a primarily reactive approach toward a combination of predictive and scheduled rebalancing.

However, forecast accuracy alone does not establish operational or financial value. A controlled pilot is necessary to determine whether acting on these predictions improves outcomes.

## 3. Proposed Operational Workflow

### Step 1: Review Network Conditions

At the beginning of each shift, dispatchers should use the Streamlit dashboard to identify:

- Stations with the highest predicted stockout risk.
- Stations currently empty or full.
- Repeat-stockout locations.
- Expected inventory imbalances based on time of day and proximity to CTA L stations.

Dispatchers should verify the forecast timestamp and applicable prediction window before acting.

### Step 2: Prioritize Stations

The forecast should serve as a candidate list rather than a mandatory list of stops.

Dispatchers should consider:

- Predicted probability of a stockout.
- Expected rider demand.
- Current bike and dock availability.
- Travel time from the nearest available crew.
- Truck capacity and available inventory.
- Historical frequency and duration of stockouts.

A high-risk station with substantial rider demand and a nearby crew may represent a better intervention opportunity than an equally high-risk station requiring a long detour.

### Step 3: Coordinate Pickup and Drop-Off Locations

Where possible, crews should pair stations predicted to become full with nearby stations predicted to become empty.

This would allow a single route to address two inventory imbalances while reducing unnecessary truck movements.

Route optimization is not currently implemented in the project and would require additional information about truck locations, road travel times, crew availability, and vehicle capacity.

### Step 4: Record Intervention Outcomes

For each dispatched intervention, the operations team should record:

- Station identifier.
- Dispatch and arrival timestamps.
- Bikes picked up or dropped off.
- Truck travel distance.
- Station inventory before and after intervention.
- Whether a stockout occurred following the intervention.

These records would provide direct evidence of rebalancing effectiveness and support future improvements to the predictive model.

## 4. Resource Allocation Strategy

The forecast evaluation demonstrates a trade-off between the number of stations flagged and the proportion of new stockouts identified.

| Stations Flagged per Hour | Approximate Share of New Stockouts Captured |
|---|---:|
| 5 | 14% |
| 10 | 23% |
| 25 | 43% |
| 50 | 62% |
| 100 | 80% |

Expanding the candidate list increases coverage but produces diminishing returns and may exceed available crew capacity.

The recommended starting point is a 25-station candidate list, with dispatchers selecting feasible interventions based on available resources.

The appropriate list size should ultimately be determined by crew capacity, intervention costs, and expected operational benefits rather than forecast performance alone.

### Geographic and Time-Based Prioritization

The project's findings suggest three complementary strategies:

| Station Category | Recommended Action |
|---|---|
| Repeat-stockout stations | Prioritize recurring high-demand locations for preventive interventions. |
| Stations near CTA L stops | Anticipate morning dock shortages and evening bike shortages using historical commuter patterns. |
| Chronically empty stations | Investigate potential maintenance, capacity, demand, or service coverage issues before repeatedly dispatching trucks. |

This approach distinguishes temporary inventory imbalances from persistent structural problems that may require different solutions.

## 5. Measuring Business Impact

The primary objective should be to improve station availability without creating disproportionate increases in operating costs.

### Primary KPI

**Stockout minutes per 100 in-service station-hours**

Formula:

    (Total empty and full minutes / Total in-service station minutes) * 6,000

Normalizing by in-service station-hours allows comparisons across station groups and periods with different levels of network activity.

Empty and full stockout minutes should also be reported separately.

### Supporting KPIs

| KPI | Definition | Purpose |
|---|---|---|
| Stockout frequency | Number of stockout episodes lasting at least five minutes per 100 station-hours | Measures how frequently service disruptions occur. |
| Average stockout duration | Total stockout minutes divided by stockout episodes | Measures how quickly inventory imbalances are resolved. |
| Crew response time | Time between dispatch and arrival | Evaluates operational responsiveness. |
| Forecast recall at K | Share of actual new stockouts appearing in the top K predictions | Measures the usefulness of the candidate list. |
| Rebalancing efficiency | Bikes successfully relocated per crew-hour | Measures workforce productivity. |
| Cost per station-hour of availability gained | Incremental operating cost divided by estimated stockout hours avoided | Evaluates financial efficiency. |
| Completed trips | Number of completed trips within comparable station groups | Evaluates potential rider and commercial benefits. |

### Operational Guardrails

Improvements in station availability should not come at the expense of:

- Excessive truck mileage or fuel consumption.
- Increased crew overtime.
- Reduced availability at stations supplying bikes.
- Deteriorating service in lower-demand or underserved neighborhoods.

## 6. Proposed Pilot Program

A controlled pilot would help determine whether predictive rebalancing produces measurable improvements over existing operations.

### Phase 1: Baseline Assessment

Suggested duration: two weeks.

- Establish current stockout frequency and duration.
- Measure existing rebalancing activity and operating costs.
- Identify comparable station groups based on historical demand, location, capacity, and stockout behavior.

### Phase 2: Shadow Deployment

Suggested duration: one week.

- Generate predictive station rankings without changing dispatch decisions.
- Compare model recommendations against actual stockouts.
- Assess whether the recommended stations are operationally feasible to reach.
- Collect dispatcher feedback on the dashboard and ranking system.

### Phase 3: Controlled Operational Pilot

Suggested duration: four weeks.

- Treatment group: dispatch decisions supported by predictive station rankings.
- Control group: existing rebalancing procedures.
- Assign comparable geographic clusters rather than individual neighboring stations where possible, reducing interference between treatment and control operations.
- Track station availability, completed trips, truck mileage, crew utilization, and intervention costs.

The proposed durations are starting points. The final pilot duration should depend on observed variability and the sample size required to detect a meaningful improvement.

### Phase 4: Evaluation

Compare changes in outcomes between treatment and control groups relative to their respective baselines.

Account for:

- Weekday and weekend demand differences.
- Weather conditions.
- Seasonal changes.
- Station capacity.
- Differences in crew availability.

Expand deployment only if predictive rebalancing demonstrates meaningful improvements in station availability at an acceptable incremental cost.

## 7. Financial Evaluation

The financial value of predictive rebalancing depends on whether additional ride opportunities and operational savings outweigh implementation and operating costs.

### Potential Benefits

- Additional completed rides resulting from improved bike availability.
- Fewer unnecessary or inefficient truck movements.
- Reduced time spent responding to prolonged stockouts.
- Improved rider satisfaction and service reliability.

### Potential Costs

- Additional truck mileage and fuel.
- Crew labor and overtime.
- Increased Snowflake compute consumption.
- Dashboard maintenance and model monitoring.
- Dispatcher training and workflow integration.

### Financial Framework

    Incremental ride contribution =
        Additional completed rides * Contribution margin per ride

    Net operational benefit =
        Incremental ride contribution
        + Operational cost savings
        - Incremental operating costs
        - Incremental technology costs

### Illustrative Break-Even Scenario

Assume the following hypothetical daily values:

| Assumption | Value |
|---|---:|
| Additional crew and transportation costs | $200 |
| Additional technology costs | $20 |
| Operational cost savings | $70 |
| Contribution margin per additional completed ride | $3 |

The remaining incremental cost would be:

    $200 + $20 - $70 = $150 per day

The break-even requirement would therefore be:

    $150 / $3 = 50 additional completed rides per day

Under these assumptions, the intervention would need to generate 50 additional completed rides per day to break even.

These figures are illustrative and are not actual Lyft financial or operational data. Actual implementation decisions would require internal cost, revenue, and dispatch information.

Stockout minutes should not be directly equated with lost rides, since some riders may use alternative stations or transportation options.

## 8. Technical Requirements for Operational Deployment

The current architecture captures station status every minute, loads new raw data into Snowflake hourly, and executes the Airflow transformation and forecasting pipeline once per day.

This is sufficient to demonstrate the project's analytical capabilities but limits its usefulness for continuous dispatch decisions.

The scheduled morning forecast is generated partway into the hour it predicts. Consequently, the reported next-hour model performance should not be interpreted as a guaranteed full hour of operational warning.

Before continuous operational deployment, the following improvements are recommended:

| Requirement | Proposed Improvement |
|---|---|
| Forecast freshness | Incrementally process new station-hours and generate updated forecasts hourly. |
| Actionable lead time | Evaluate and serve two-hour forecasts before their target window begins. |
| Data reliability | Retain existing dbt quality checks and introduce alerts for stale station data and expired forecasts. |
| Compute efficiency | Replace unnecessary full-table rebuilds with incremental transformations where feasible. |
| Dispatch integration | Incorporate truck locations, crew availability, and vehicle capacity. |
| Intervention tracking | Integrate actual dispatch records rather than relying exclusively on inferred rebalancing events. |
| Seasonal reliability | Extend data collection through spring and summer and reevaluate model performance. |

The project's two-hour forecast captured approximately 32% of new stockouts using a 25-station list, compared with 19% using historical station patterns.

Although this is lower than the next-hour forecast's coverage, the additional planning time may make it more actionable for dispatchers. This trade-off should be evaluated during the pilot.

## 9. Operational Risks and Mitigation

| Risk | Potential Impact | Mitigation |
|---|---|---|
| False-positive predictions | Unnecessary truck movements | Combine forecast risk with current inventory and dispatch feasibility. |
| Stale forecasts | Crews respond to outdated conditions | Display forecast timestamps and suppress expired recommendations. |
| Seasonal model drift | Reduced accuracy during peak riding months | Monitor performance and retrain using additional seasonal data. |
| Incomplete rebalancing detection | Incorrect assessment of crew effectiveness | Validate inferred movements against actual dispatch records. |
| Excessive compute costs | Reduced financial viability | Use incremental processing and monitor Snowflake credit consumption. |
| Geographic service imbalance | Lower-demand neighborhoods receive insufficient service | Establish minimum availability standards across geographic areas. |
| Low dispatcher adoption | Predictions do not influence operational decisions | Involve dispatchers in dashboard design and collect structured feedback. |

## 10. Conclusion

The Divvy stockout forecasting pipeline provides a foundation for transitioning toward more proactive bike-share operations.

Its primary value is not simply predicting which stations may run out, but helping dispatchers allocate limited rebalancing resources more effectively.

The recommended next step is a controlled operational pilot that combines predictive rankings with existing dispatch knowledge and measures improvements in station availability, crew efficiency, and financial outcomes.

Scaling the solution should depend on demonstrated operational benefits rather than predictive accuracy alone.

## References

- [Project README](../README.md)
- [Final Project Presentation](slides/Divvy_Stockouts_Final_Deck.pdf)
- [Forecast Training and Evaluation](../notebooks/stockout_forecast.ipynb)
- [Airflow Orchestration](../airflow/dags/divvy_daily.py)
- [Streamlit Dashboard](../apps/dashboard/streamlit_app.py)
- [Analytical SQL Queries](../snowflake/queries/)

All project findings referenced in this document are based on the original project's evaluation period. The proposed operational workflows, pilot design, KPIs, and financial scenarios are recommendations for future implementation and have not been tested in Lyft's production environment.
