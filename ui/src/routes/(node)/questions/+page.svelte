<script lang="ts">
  import { createClient } from '#lib/api/client.ts';
  import ErrorBanner from '#lib/components/ErrorBanner.svelte';
  import MoreButton from '#lib/components/MoreButton.svelte';
  import QuestionTable from '#lib/components/QuestionTable.svelte';
  import { More } from '#lib/more.svelte.ts';
  import { QUESTIONS_PAGE, readQuestions } from '#lib/questions.ts';
  import type { PageData } from './$types';

  // Every question the member can read, newest first, 25 a page with More (DIG-800). The row opens the
  // question. There is no Post button: a question is asked from the Inbox's Post.
  interface Props {
    data: PageData;
  }

  let { data }: Props = $props();
  const client = createClient();
  const questions = $derived(
    new More(
      data.questions,
      (x) => x.id,
      (page) => readQuestions(client, {}, page),
      QUESTIONS_PAGE
    )
  );
</script>

<QuestionTable
  rows={questions.rows}
  self={data.self}
  label="Questions"
  empty="No questions yet. Questions you and others ask show here."
/>
<ErrorBanner errors={questions.errors} />
<MoreButton list={questions} label="More questions" />
