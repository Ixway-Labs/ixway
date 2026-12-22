#!/usr/bin/env node

import { checkIxway, type DoctorOptions } from "./doctor.js";

async function main(argv: string[]): Promise<number> {
  const endpoint = argv[0];
  if (!endpoint) {
    process.stderr.write("usage: ixway-doctor ENDPOINT [--dialect DIALECT] [--expect-model MODEL]\n");
    return 2;
  }

  const dialect = option(argv, "--dialect") as DoctorOptions["dialect"];
  const expectModel = option(argv, "--expect-model");
  const modelKey = process.env.IXWAY_API_KEY ?? "";

  try {
    const result = await checkIxway(endpoint, modelKey, { dialect, expectModel });
    process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
    return 0;
  } catch (error) {
    process.stderr.write(`${JSON.stringify({ status: "error", error: error instanceof Error ? error.message : "unknown error" })}\n`);
    return 1;
  }
}

function option(argv: string[], name: string): string | undefined {
  const index = argv.indexOf(name);
  return index >= 0 ? argv[index + 1] : undefined;
}

process.exitCode = await main(process.argv.slice(2));
