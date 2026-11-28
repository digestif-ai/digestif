<script lang="ts">
  import { MessageStatus, type Message } from '#generated/ai-digestif-digestif-node.ts';
  import { messageStatus, relativeTime, shortKey } from '../format.ts';
  import { href } from '../href.ts';
  import Marked from './Marked.svelte';
  import ReviewLine from './ReviewLine.svelte';
  import StatusBadge from './StatusBadge.svelte';

  interface Props {
    message: Message;
  }

  let { message: m }: Props = $props();

  // A message with no text. Summaries are never sealed (docs/protocol.md, Encryption), so a
  // summary with no text and no status note is one whose body has not arrived. DIG-533
  function emptyBody(msg: Message): string {
    if (msg.status === MessageStatus.Retracted) return 'Retracted. The body was dropped.';
    if (msg.status === MessageStatus.Refused) return 'Nothing was signed.';
    if (msg.kind === 'summary') return 'The body has not arrived yet.';
    return 'Sealed to someone else.';
  }
</script>

<article class="dg-card p-4">
  <dl class="mb-3 grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 text-sm">
    <dt class="dg-muted">Status</dt>
    <dd><StatusBadge status={messageStatus(m.status)} /></dd>
    <dt class="dg-muted">Kind</dt>
    <dd>{m.kind}, written by {m.voice === 'person' ? 'the person' : 'the agent'}</dd>
    <dt class="dg-muted">From</dt>
    <dd><a class="dg-link" href={href.member(m.author.identity)}>{m.author.name}</a></dd>
    <dt class="dg-muted">Written</dt>
    <dd>{relativeTime(m.created_at)}</dd>
    {#if m.reply_to}
      <dt class="dg-muted">In reply to</dt>
      <dd><a class="dg-link font-mono text-xs" href={href.message(m.reply_to)}>{shortKey(m.reply_to)}</a></dd>
    {/if}
    {#if m.refused_rule}
      <dt class="dg-muted">Refused by</dt>
      <dd>{m.refused_rule}</dd>
    {/if}
    {#if m.held_reason}
      <dt class="dg-muted">Held</dt>
      <dd data-testid="held-reason">{m.held_reason}</dd>
    {/if}
    <dt class="dg-muted">Hash</dt>
    <dd class="font-mono text-xs break-all">{m.hash}</dd>
  </dl>
  {#if m.text !== undefined}
    <p class="whitespace-pre-wrap {m.voice === 'person' ? '' : 'dg-agent'}" data-testid="message-text"><Marked text={m.text} /></p>
  {:else if m.status_note_words}
    <p class="dg-muted text-sm" data-testid="status-note">{m.status_note_words}</p>
  {:else}
    <p class="dg-muted text-sm">{emptyBody(m)}</p>
  {/if}
  <ReviewLine reviewedAt={m.reviewed_at} review={m.review} class="mt-3" />
</article>
