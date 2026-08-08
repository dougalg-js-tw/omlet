import { type AnalysisMetadata } from "./AnalysisMetadata";
import { type Component } from "./Component";
import { type Export } from "./Export";
import { type InvalidDependency } from "./InvalidDependency";
import { type Repository } from "./Repository";

export interface AnalysisResult {
    components: Component[];
    exports: Export[];
    meta: AnalysisMetadata;
    repository?: Repository;
    invalid_dependencies?: InvalidDependency[];
    /**
     * ISO 8601 timestamp to record the analysis at, instead of the time it was received. Sent by the
     * CLI's `--analyzed-at` and only honored when `ALLOW_ANALYSIS_BACKFILL` is enabled.
     *
     * Stays a string on the request: `requestValidator` validates against the schema but discards
     * Joi's coerced value, so callers have to parse it themselves.
     */
    analyzed_at?: string;
}
