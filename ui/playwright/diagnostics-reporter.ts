// Prints the page diagnostics of every failed attempt (playwright/fixtures.ts) whole, after the list
// reporter's summary. A shard publishes the tail of its log, and a test that failed early in the run
// is long out of that tail by the end, so the evidence is printed last, where the tail keeps it
// (ISS-333881). The list reporter prints the same attachment cut at 300 characters.
import type { FullResult, Reporter, TestCase, TestResult } from '@playwright/test/reporter';
import { DIAGNOSTICS_ATTACHMENT } from './faults.ts';

export default class DiagnosticsReporter implements Reporter {
  private readonly failed: string[] = [];

  onTestEnd(test: TestCase, result: TestResult): void {
    const body = result.attachments.find((a) => a.name === DIAGNOSTICS_ATTACHMENT)?.body?.toString();
    if (body === undefined) return;
    const attempt = result.retry === 0 ? '' : ' (retry #' + String(result.retry) + ')';
    this.failed.push(['--- page diagnostics: ' + test.titlePath().filter(Boolean).join(' > ') + attempt, body, '---'].join('\n'));
  }

  onEnd(_result: FullResult): void {
    if (this.failed.length === 0) return;
    process.stdout.write(['', ...this.failed, ''].join('\n') + '\n');
  }

  printsToStdio(): boolean {
    return false;
  }
}
