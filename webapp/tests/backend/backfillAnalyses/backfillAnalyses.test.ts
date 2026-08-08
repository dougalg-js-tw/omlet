import { type Express } from "express";
import { StatusCodes as httpStatus } from "http-status-codes";
import { Types } from "mongoose";
import request from "supertest";

import { createApp } from "../../../src/backend/app";
import { isAnalysisInProgress, objectIdAtTime } from "../../../src/backend/service/analysis/analysis";
import { AnalysisModel } from "../../../src/backend/service/analysis/models";
import { LoginProviderType } from "../../../src/backend/service/auth/models";
import { HistoricComponentIndexModel } from "../../../src/backend/service/component/models";
import { config } from "../../../src/config/backend";
import { generateToken } from "../../helper/auth";
import { createUser } from "../../helper/user";
import { createWorkspace } from "../../helper/workspace";
// A trimmed, self-contained payload: these tests only assert on analysis timestamps, so there's no
// reason to pay for the full 270-component fixture on every ingest.
import minimalAnalysis from "../files/minimal-analysis.json";

const workspaceId = "668e79460465a2f58373d7c9";
const workspaceSlug = "bf001aab";

// Well before any date the fixtures use, so the backdated analysis is unambiguously in the past.
const ANALYZED_AT = "2023-05-17T08:30:00.000Z";

// Ingestion is still slower than the suite's 30s default under parallel load.
const TEST_TIMEOUT = 180000;

/** Reads the created analysis' id out of a POST /analyses response body. */
function analysisIdOf(res: request.Response): string {
    return (res.body as { data: { id: string; }; }).data.id;
}

/** Polls until `read` returns something truthy, so tests don't hard-code how slow ingestion is. */
async function waitFor<T>(read: () => Promise<T | undefined>, timeoutMs = 120000): Promise<T> {
    const deadline = Date.now() + timeoutMs;

    for (;;) {
        const value = await read();
        if (value) {
            return value;
        }

        if (Date.now() > deadline) {
            throw new Error(`Timed out after ${timeoutMs}ms waiting for a value`);
        }

        await new Promise(resolve => setTimeout(resolve, 500));
    }
}

let app: Express;

describe("Backfilling analyses", () => {
    const email = "backfill@email";
    let token: string;

    beforeAll(async () => {
        const user = await createUser({
            _id: "66a0ee2c091e46dc32382830",
            email,
        });

        await createWorkspace({
            _id: workspaceId,
            name: "backfillWorkspace",
            slug: workspaceSlug,
            userId: user.id,
        });

        token = generateToken({ userId: user.id, email, loginProvider: LoginProviderType.Google });

        app = await createApp({ addViteMw: false });
    });

    afterEach(() => {
        config.ALLOW_ANALYSIS_BACKFILL = false;
    });

    // The route keeps working after the response is sent. Give that a bounded chance to drain so it
    // doesn't log into teardown; don't fail the suite if it doesn't, since the assertions are done.
    afterAll(async () => {
        const deadline = Date.now() + 20000;

        while (Date.now() < deadline && await isAnalysisInProgress(workspaceId)) {
            await new Promise(resolve => setTimeout(resolve, 500));
        }
    }, TEST_TIMEOUT);

    describe("objectIdAtTime", () => {
        it("should build an id whose embedded timestamp round-trips to the given date", () => {
            for (const iso of ["2019-11-05T13:45:12.000Z", "2023-05-17T08:30:00.000Z", "2025-03-01T00:00:00.000Z"]) {
                const date = new Date(iso);

                expect(objectIdAtTime(date).getTimestamp().toISOString()).toBe(iso);
            }
        });

        it("should not collide for two ids in the same second", () => {
            const date = new Date(ANALYZED_AT);

            expect(objectIdAtTime(date).equals(objectIdAtTime(date))).toBe(false);
        });
    });

    it("should reject analyzed_at when backfilling is disabled", async () => {
        config.ALLOW_ANALYSIS_BACKFILL = false;

        const res = await request(app)
            .post(`/api/workspaces/${workspaceSlug}/analyses`)
            .set("Cookie", `omlet-auth-token=${token}`)
            .send({ ...minimalAnalysis, analyzed_at: ANALYZED_AT });

        expect(res.status).toBe(httpStatus.BAD_REQUEST);
    });

    it("should reject an analyzed_at in the future", async () => {
        config.ALLOW_ANALYSIS_BACKFILL = true;

        const res = await request(app)
            .post(`/api/workspaces/${workspaceSlug}/analyses`)
            .set("Cookie", `omlet-auth-token=${token}`)
            .send({ ...minimalAnalysis, analyzed_at: "2999-01-01T00:00:00.000Z" });

        expect(res.status).toBe(httpStatus.BAD_REQUEST);
    });

    it("should record the analysis at analyzed_at when backfilling is enabled", async () => {
        config.ALLOW_ANALYSIS_BACKFILL = true;

        const res = await request(app)
            .post(`/api/workspaces/${workspaceSlug}/analyses`)
            .set("Cookie", `omlet-auth-token=${token}`)
            .send({ ...minimalAnalysis, analyzed_at: ANALYZED_AT });

        expect(res.status).toBe(httpStatus.OK);

        const analysis = await AnalysisModel.findById(new Types.ObjectId(analysisIdOf(res))).lean();

        expect(analysis).not.toBeNull();
        expect(analysis!.createdAt.toISOString()).toBe(ANALYZED_AT);

        // The over-time charts label each point with the ObjectId's timestamp, so it has to agree
        // with createdAt or the point still plots at today.
        expect(analysis!._id.getTimestamp().toISOString()).toBe(ANALYZED_AT);

        // The index is written after the response is sent, so poll for it rather than guessing how
        // long the post-analysis work takes.
        const index = await waitFor(async () => {
            const [doc] = await HistoricComponentIndexModel
                .find({ workspace: workspaceId }, { analyzedAt: 1 })
                .lean();

            return doc;
        });

        expect(index.analyzedAt.toISOString()).toBe(ANALYZED_AT);
    }, TEST_TIMEOUT);

    it("should stamp the analysis with the current time when analyzed_at is omitted", async () => {
        const before = Date.now();

        const res = await request(app)
            .post(`/api/workspaces/${workspaceSlug}/analyses`)
            .set("Cookie", `omlet-auth-token=${token}`)
            .send(minimalAnalysis);

        expect(res.status).toBe(httpStatus.OK);

        const analysis = await AnalysisModel.findById(new Types.ObjectId(analysisIdOf(res))).lean();

        expect(analysis!.createdAt.getTime()).toBeGreaterThanOrEqual(before);
    }, TEST_TIMEOUT);
});
