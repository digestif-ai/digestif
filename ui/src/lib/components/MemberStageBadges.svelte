<script lang="ts">
  // A member's Stage (DES-376): Revoked once their identity is revoked, else the stage they hold,
  // with In review beside it while they are in review. Every page that shows a member's Stage
  // renders it here: the Members list, the member page and the admin's review item.
  import type { Member, MemberSummary } from '#generated/ai-digestif-digestif-node.ts';
  import { memberRowStage } from '../format.ts';
  import { IN_REVIEW } from '../review.ts';
  import StatusBadge from './StatusBadge.svelte';

  interface Props {
    member: Member | MemberSummary;
  }

  let { member }: Props = $props();
</script>

<StatusBadge status={memberRowStage(member)} />{#if member.in_review_since}<StatusBadge status={IN_REVIEW} />{/if}
