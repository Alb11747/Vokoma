import { readFileSync } from "node:fs";
import { preview } from "./preview.js";

try {
  const report = preview(JSON.parse(readFileSync(0, "utf8")));
  console.log(JSON.stringify(report, null, 2));
} catch {
  console.error(
    "Cannot read cleanup snapshot. Check the JSON format in the server README.",
  );
  process.exitCode = 1;
}
