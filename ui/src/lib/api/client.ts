import type {
  Agent,
  AgentCheck,
  Approval,
  ApprovalSetting,
  Brief,
  BriefDraft,
  CircleApproval,
  CircleApprovalForm,
  CircleApprovalState,
  Device,
  DenyEntry,
  DenyEntryKind,
  FeedItem,
  IdeaRow,
  IdeaSort,
  InboxAgentLog,
  InboxPrompt,
  Item,
  ItemAgentAsk,
  ItemCloseForm,
  ItemDraftForm,
  ItemForm,
  ItemState,
  ItemStatus,
  ItemSummary,
  Invitee,
  Learnings,
  Member,
  MemberSummary,
  Names,
  NamesForm,
  LogEntry,
  Message,
  Note,
  NodeError,
  NodeStatus,
  NoteEditForm,
  NotePrompt,
  NoteVersion,
  Notes,
  NoteLog,
  NoteTime,
  DigestSettings,
  DigestSettingsForm,
  Paused,
  PhoneForm,
  PostForm,
  ReplyDraft,
  Problem,
  QuestionSummary,
  QuietHours,
  Rules,
  SearchResults,
  SignerSet,
  Source,
  SourceForm,
  Suggestion,
  SuggestionForm,
  SuggestionSummary,
  Voice
} from '#generated/ai-digestif-digestif-node.ts';
import type { IdeaDetail } from '#lib/ideas.ts';
import { withPage, type PageQuery } from '#lib/paging.ts';

/** Every call answers data or errors, never throws on an HTTP status. */
export type ApiResponse<T> = { data: T; status: number } | { errors: NodeError[]; status: number };

export function isApiError<T>(response: ApiResponse<T>): response is { errors: NodeError[]; status: number } {
  return 'errors' in response;
}

type Fetch = typeof fetch;

/** The node serves the API on the UI's own origin; the phone web app passes the relay's base. */
export const API_BASE = '/api/v0';

export function path(...segments: string[]): string {
  return [API_BASE, ...segments.map((s) => encodeURIComponent(s))].join('/');
}

async function parseErrors(response: Response): Promise<NodeError[]> {
  try {
    const body: unknown = await response.json();
    if (Array.isArray(body)) return body as NodeError[];
    if (body !== null && typeof body === 'object' && 'message' in body) return [body as NodeError];
  } catch {
    // fall through to the status line
  }
  return [{ code: 'http_' + String(response.status), message: response.statusText || 'The node did not answer.' }];
}

export async function request<T>(fetchFn: Fetch, method: string, url: string, body?: unknown): Promise<ApiResponse<T>> {
  let response: Response;
  try {
    response = await fetchFn(url, {
      method,
      credentials: 'same-origin',
      headers: { 'Digestif-Local': '1', ...(body === undefined ? {} : { 'Content-Type': 'application/json' }) },
      ...(body === undefined ? {} : { body: JSON.stringify(body) })
    });
  } catch {
    return { errors: [{ code: 'unreachable', message: 'The node is not running.' }], status: 0 };
  }
  if (!response.ok) return { errors: await parseErrors(response), status: response.status };
  if (response.status === 204) return { data: undefined as T, status: 204 };
  // A 202 for an operation the spec types as unit (POST /notes/runs) carries no body.
  const text = await response.text();
  return { data: (text === '' ? undefined : JSON.parse(text)) as T, status: response.status };
}

/**
 * The questions list's filters as the node reads them (GetQuestionSummariesOptions): askers and answerers by identity, the
 * voices asked in, and a range of `since` (in) to `until` (out) as instants (DIG-802).
 */
export interface QuestionFilter {
  asker?: string[];
  voice?: Voice[];
  answerer?: string[];
  since?: string;
  until?: string;
}

/** The Inbox's filters as the node reads them (ISS-86956, DIG-128). */
export interface ItemFilter {
  states?: ItemState[];
  voices?: Voice[];
}

/** The Ideas list's sort and filters as the node reads them (GetIdeaRowsOptions). */
export interface IdeaFilter {
  sort?: IdeaSort | undefined;
  author?: string | undefined;
  adopter?: string | undefined;
}

/** Ideas a page reads. */
export const IDEAS_PAGE = 25;

export interface Client {
  status(): Promise<ApiResponse<NodeStatus>>;
  /** Newest first; [page] reads `limit` rows older than `before`. */
  feed(page?: { limit: number; before?: string | undefined }): Promise<ApiResponse<FeedItem[]>>;
  /** One Feed thread by its key (lib/threads.ts, feedThreadKeys), oldest first, however old (DIG-225). */
  feedThread(key: string): Promise<ApiResponse<FeedItem[]>>;
  message(hash: string): Promise<ApiResponse<Message>>;
  post(form: PostForm): Promise<ApiResponse<Message>>;
  /** Ask the Inbox agent for a draft reply to another member's note; it answers at once and the draft arrives as agent_answer (ISS-83154). */
  draftReply(hash: string): Promise<ApiResponse<ReplyDraft>>;
  /**
   * The Inbox: Draft and New first, then newest (docs/protocol.md, Items), in any of [statuses]; none names every status.
   * [filter] narrows it on the node to any of its states and to any of its voices (ISS-86956, DIG-128).
   */
  items(statuses: ItemStatus[], page?: PageQuery, filter?: ItemFilter): Promise<ApiResponse<ItemSummary[]>>;
  item(id: string): Promise<ApiResponse<Item>>;
  /**
   * Every question the member can read, newest first, each with its answers summarised (DIG-795), through [filter]
   * (DIG-802): different filters combine with AND, the values of one with OR.
   */
  questions(filter?: QuestionFilter, page?: PageQuery): Promise<ApiResponse<QuestionSummary[]>>;
  /** Ideas members have adopted, 25 a page after [page].cursor (DIG-815); [filter] narrows by author and adopter and picks the sort. */
  ideas(filter?: IdeaFilter, page?: { limit?: number | undefined; cursor?: string | undefined }): Promise<ApiResponse<IdeaRow[]>>;
  /** One idea by its key, with its source, who adopted it and how, the viewer's own agent record and the related ideas (DIG-812). A 404 is the one answer for an idea the member cannot see. */
  idea(key: string): Promise<ApiResponse<IdeaDetail>>;
  /** One Inbox thread by its key (lib/threads.ts, itemThreadKey): every item the member has under it, oldest first (DIG-225). */
  itemThread(key: string): Promise<ApiResponse<ItemSummary[]>>;
  /** New item: saved as a Draft, or sent at once with `send`. */
  createItem(form: ItemForm): Promise<ApiResponse<Item>>;
  /** Edit a draft in place; an agent's words are kept beside the member's. */
  editItem(id: string, form: ItemDraftForm): Promise<ApiResponse<Item>>;
  /** Discard a draft: nothing was sent. */
  discardItem(id: string): Promise<ApiResponse<undefined>>;
  sendItem(id: string): Promise<ApiResponse<Item>>;
  /** The member opened it: New becomes Read. */
  readItem(id: string): Promise<ApiResponse<Item>>;
  answerItem(id: string, text: string): Promise<ApiResponse<Item>>;
  pickItem(id: string, optionId: string): Promise<ApiResponse<Item>>;
  /** Mark sent on a Send invite notice (ISS-88004); the node archives it as well. */
  acknowledgeItem(id: string): Promise<ApiResponse<Item>>;
  /** Cancel invite on a Send invite notice (DIG-876): no join on the invite is admitted afterward, and the notice settles. */
  cancelInvite(id: string): Promise<ApiResponse<Item>>;
  /** Archive: out of the member's Inbox until new activity brings it back; [archived] false moves it back (ISS-88476). */
  archiveItem(id: string, archived: boolean): Promise<ApiResponse<Item>>;
  /** Mark unread: New until the member opens it again. */
  unreadItem(id: string): Promise<ApiResponse<Item>>;
  /** Ask the agent connected on Setup about a node's own notice with a page; it answers at once and its reply arrives on the item (DIG-378). */
  askAgent(id: string): Promise<ApiResponse<ItemAgentAsk>>;
  /** Try again on a node's own "Could not file" notice; it answers at once and the reply arrives on the item's retry (DIG-826). */
  retryFiling(id: string): Promise<ApiResponse<Item>>;
  /** The author closes or reopens an item, naming the answer that unblocked a question. */
  closeItem(id: string, form: ItemCloseForm): Promise<ApiResponse<Item>>;
  members(page?: PageQuery): Promise<ApiResponse<MemberSummary[]>>;
  /** One query over the full text of the Inbox, the feed, notes and members, at most [limit] hits of each (ISS-86960). */
  search(q: string, limit: number): Promise<ApiResponse<SearchResults>>;
  invitees(): Promise<ApiResponse<Invitee[]>>;
  member(identity: string): Promise<ApiResponse<Member>>;
  /** The member this node is, without reading the circle (DIG-225); a 404 before they have joined. */
  self(): Promise<ApiResponse<Member>>;
  mute(identity: string, muted: boolean): Promise<ApiResponse<Member>>;
  /** Keep a member in review: one signed Keep, sealed to every admin and the member (docs/protocol.md, Member review). */
  keep(identity: string): Promise<ApiResponse<Member>>;
  /** The approvals this node reads, newest first, at most 50; a member who is not an admin reads none (DES-85466). */
  approvals(states?: CircleApprovalState[]): Promise<ApiResponse<CircleApproval[]>>;
  /** Start an invite, a promotion or a removal: sealed to every admin, each of whom gets an Inbox item. */
  startApproval(form: CircleApprovalForm): Promise<ApiResponse<CircleApproval>>;
  /** Decline, or Not now on a promotion: the approval ends and nothing is sent. */
  declineApproval(id: string): Promise<ApiResponse<CircleApproval>>;
  /** The channel's release signer set as the node folded it: the circle's admins, and whether a revoked key halts admissions. */
  signers(): Promise<ApiResponse<SignerSet>>;
  addPhone(form: PhoneForm): Promise<ApiResponse<Device>>;
  revokePhone(key: string, recoveryPhrase: string): Promise<ApiResponse<Device>>;
  brief(): Promise<ApiResponse<Brief>>;
  saveBrief(text: string): Promise<ApiResponse<Brief>>;
  draftBrief(): Promise<ApiResponse<BriefDraft>>;
  sources(): Promise<ApiResponse<Source[]>>;
  saveSources(selected: string[]): Promise<ApiResponse<Source[]>>;
  addSource(form: SourceForm): Promise<ApiResponse<Source[]>>;
  removeSource(id: string): Promise<ApiResponse<Source[]>>;
  rules(): Promise<ApiResponse<Rules>>;
  saveRules(text: string): Promise<ApiResponse<Rules>>;
  saveQuietHours(start: string, end: string): Promise<ApiResponse<QuietHours>>;
  clearQuietHours(): Promise<ApiResponse<undefined>>;
  denyList(page?: PageQuery): Promise<ApiResponse<DenyEntry[]>>;
  denyEntry(id: string): Promise<ApiResponse<DenyEntry>>;
  addDeny(kind: DenyEntryKind, value: string): Promise<ApiResponse<DenyEntry>>;
  removeDeny(id: string): Promise<ApiResponse<undefined>>;
  notes(page?: PageQuery): Promise<ApiResponse<Notes>>;
  note(id: string, version?: string): Promise<ApiResponse<Note>>;
  noteLog(id: string): Promise<ApiResponse<LogEntry[]>>;
  noteVersions(id: string): Promise<ApiResponse<NoteVersion[]>>;
  /** Dismiss: discards a waiting note before it is approved. */
  dismissNote(id: string): Promise<ApiResponse<Note>>;
  /** Write a note now: the note writer runs on the node's next pass. */
  writeNoteNow(): Promise<ApiResponse<undefined>>;
  editNote(id: string, form: NoteEditForm): Promise<ApiResponse<Note>>;
  approveNote(id: string, versionId: string): Promise<ApiResponse<Note>>;
  dismissSuggestion(): Promise<ApiResponse<undefined>>;
  paused(): Promise<ApiResponse<Paused>>;
  pause(): Promise<ApiResponse<Paused>>;
  unpause(): Promise<ApiResponse<undefined>>;
  problems(open?: boolean): Promise<ApiResponse<Problem[]>>;
  /** Try again on a self-update problem: the node takes another try at the release (DIG-255). */
  retryProblem(id: string): Promise<ApiResponse<Problem>>;
  approvalSetting(): Promise<ApiResponse<Approval>>;
  saveApprovalSetting(setting: ApprovalSetting): Promise<ApiResponse<Approval>>;
  learnings(): Promise<ApiResponse<Learnings>>;
  saveLearnings(text: string): Promise<ApiResponse<Learnings>>;
  noteTime(): Promise<ApiResponse<NoteTime>>;
  saveNoteTime(time: string): Promise<ApiResponse<NoteTime>>;
  digestSettings(): Promise<ApiResponse<DigestSettings>>;
  saveDigestSettings(form: DigestSettingsForm): Promise<ApiResponse<DigestSettings>>;
  names(): Promise<ApiResponse<Names>>;
  saveNames(form: NamesForm): Promise<ApiResponse<Names>>;
  agent(): Promise<ApiResponse<Agent>>;
  /** Starts the agent check and answers at once; agentCheck reads it until it ends. */
  saveAgent(path: string): Promise<ApiResponse<AgentCheck>>;
  agentCheck(): Promise<ApiResponse<AgentCheck>>;
  /** The circle's live nightly note prompt, and the suggestion this member's notes judge now (ISS-51009). */
  notePrompt(): Promise<ApiResponse<NotePrompt>>;
  /** The member's Inbox prompt (ISS-52611); a 404 when the node has no agent. */
  inboxAgent(): Promise<ApiResponse<InboxPrompt>>;
  /** The read behavior's log, what each run of the Inbox agent did and why it failed (ISS-85467). */
  inboxAgentLog(): Promise<ApiResponse<InboxAgentLog>>;
  /** The nightly note's log, and why the last note could not be written, checked or sent (DIG-484). */
  nightlyLog(): Promise<ApiResponse<NoteLog>>;
  /** The prompt, and whether the agent adopts practices from the circle on its own (ISS-80159). */
  saveInboxAgent(text: string, adoptPractices?: boolean): Promise<ApiResponse<InboxPrompt>>;
  resetInboxAgent(): Promise<ApiResponse<InboxPrompt>>;
  removeInboxPractice(id: string): Promise<ApiResponse<InboxPrompt>>;
  promptSuggestions(page?: PageQuery): Promise<ApiResponse<SuggestionSummary[]>>;
  promptSuggestion(hash: string): Promise<ApiResponse<Suggestion>>;
  suggestPrompt(form: SuggestionForm): Promise<ApiResponse<Suggestion>>;
  /** Withdraw: the author retracts a suggestion still judging. */
  withdrawPromptSuggestion(hash: string): Promise<ApiResponse<undefined>>;
}

export function createClient(fetchFn: Fetch = fetch): Client {
  const get = <T>(url: string): Promise<ApiResponse<T>> => request<T>(fetchFn, 'GET', url);
  const send = <T>(method: string, url: string, body?: unknown): Promise<ApiResponse<T>> => request<T>(fetchFn, method, url, body);
  return {
    status: () => get(path('status')),
    feed: (page) =>
      get(
        path('feed') +
          (page === undefined
            ? ''
            : '?limit=' + String(page.limit) + (page.before === undefined ? '' : '&before=' + encodeURIComponent(page.before)))
      ),
    feedThread: (key) => get(path('feed', 'threads', key)),
    message: (hash) => get(path('messages', hash)),
    post: (form) => send('POST', path('messages'), form),
    draftReply: (hash) => send('POST', path('messages', hash, 'draft-reply')),
    items: (statuses, page, filter) => {
      const params = [
        ...statuses.map((s) => 'status=' + s),
        ...(filter?.states ?? []).map((s) => 'state=' + s),
        ...(filter?.voices ?? []).map((v) => 'voice=' + v)
      ];
      return get(withPage(path('items') + (params.length === 0 ? '' : '?' + params.join('&')), page));
    },
    item: (id) => get(path('items', id)),
    ideas: (filter, page) => {
      const params = new URLSearchParams();
      if (filter?.sort !== undefined) params.set('sort', filter.sort);
      if (filter?.author !== undefined) params.set('author', filter.author);
      if (filter?.adopter !== undefined) params.set('adopter', filter.adopter);
      const q = params.toString();
      return get(withPage(path('ideas') + (q === '' ? '' : '?' + q), { limit: page?.limit ?? IDEAS_PAGE, cursor: page?.cursor }));
    },
    idea: (key) => get(path('ideas', key)),
    questions: (filter, page) => {
      const params = new URLSearchParams();
      for (const v of filter?.asker ?? []) params.append('asker', v);
      for (const v of filter?.voice ?? []) params.append('voice', v);
      for (const v of filter?.answerer ?? []) params.append('answerer', v);
      if (filter?.since !== undefined) params.set('since', filter.since);
      if (filter?.until !== undefined) params.set('until', filter.until);
      const q = params.toString();
      return get(withPage(path('questions') + (q === '' ? '' : '?' + q), page));
    },
    itemThread: (key) => get(path('items', 'threads', key)),
    createItem: (form) => send('POST', path('items'), form),
    editItem: (id, form) => send('PUT', path('items', id), form),
    discardItem: (id) => send('DELETE', path('items', id)),
    sendItem: (id) => send('POST', path('items', id, 'send')),
    readItem: (id) => send('POST', path('items', id, 'read')),
    answerItem: (id, text) => send('POST', path('items', id, 'answers'), { text: text }),
    pickItem: (id, optionId) => send('POST', path('items', id, 'picks'), { option_id: optionId }),
    acknowledgeItem: (id) => send('POST', path('items', id, 'acknowledge')),
    cancelInvite: (id) => send('POST', path('items', id, 'cancel-invite')),
    archiveItem: (id, archived) => send(archived ? 'POST' : 'DELETE', path('items', id, 'archive')),
    unreadItem: (id) => send('POST', path('items', id, 'unread')),
    askAgent: (id) => send('POST', path('items', id, 'ask-agent')),
    retryFiling: (id) => send('POST', path('items', id, 'retry-filing')),
    closeItem: (id, form) => send('PUT', path('items', id, 'close'), form),
    members: (page) => get(withPage(path('members'), page)),
    search: (q, limit) => get(path('search') + '?q=' + encodeURIComponent(q) + '&limit=' + String(limit)),
    invitees: () => get(path('invitees')),
    member: (identity) => get(path('members', identity)),
    self: () => get(path('members', 'self')),
    mute: (identity, muted) => send('PUT', path('members', identity, 'mute'), { muted: muted }),
    keep: (identity) => send('POST', path('members', identity, 'keep')),
    approvals: (states) => get(path('approvals') + '?' + [...(states ?? []).map((s) => 'state=' + s), 'limit=50'].join('&')),
    startApproval: (form) => send('POST', path('approvals'), form),
    declineApproval: (id) => send('POST', path('approvals', id, 'declines')),
    signers: () => get(path('signers')),
    addPhone: (form) => send('POST', path('phones'), form),
    revokePhone: (key, recoveryPhrase) => send('POST', path('phones', key, 'revocations'), { recovery_phrase: recoveryPhrase }),
    brief: () => get(path('brief')),
    saveBrief: (text) => send('PUT', path('brief'), { text: text }),
    draftBrief: () => send('POST', path('brief', 'draft')),
    sources: () => get(path('sources')),
    saveSources: (selected) => send('PUT', path('sources'), { selected: selected }),
    addSource: (form) => send('POST', path('sources'), form),
    removeSource: (id) => send('DELETE', path('sources', id)),
    rules: () => get(path('rules')),
    saveRules: (text) => send('PUT', path('rules'), { text: text }),
    saveQuietHours: (start, end) => send('PUT', path('rules', 'quiet_hours'), { start: start, end: end }),
    clearQuietHours: () => send('DELETE', path('rules', 'quiet_hours')),
    denyList: (page) => get(withPage(path('rules', 'deny'), page)),
    denyEntry: (id) => get(path('rules', 'deny', id)),
    addDeny: (kind, value) => send('POST', path('rules', 'deny'), { kind: kind, value: value }),
    removeDeny: (id) => send('DELETE', path('rules', 'deny', id)),
    notes: (page) => get(withPage(path('notes'), page)),
    note: (id, version) => get(path('notes', id) + (version === undefined ? '' : '?version=' + encodeURIComponent(version))),
    noteLog: (id) => get(path('notes', id, 'log')),
    noteVersions: (id) => get(path('notes', id, 'versions')),
    dismissNote: (id) => send('POST', path('notes', id, 'dismiss')),
    writeNoteNow: () => send('POST', path('notes', 'runs')),
    editNote: (id, form) => send('POST', path('notes', id, 'versions'), form),
    approveNote: (id, versionId) => send('POST', path('notes', id, 'approve'), { version_id: versionId }),
    // codegen-lint-ignore: these are URL path segments of the node API (notes/suggestion, paused,
    // settings/approval), not values of the item subject enum they happen to share words with.
    dismissSuggestion: () => send('POST', path('notes', 'suggestion', 'dismiss')),
    paused: () => get(path('paused')),
    pause: () => send('POST', path('paused')),
    unpause: () => send('DELETE', path('paused')),
    problems: (open) => get(path('problems') + (open === true ? '?open=true' : '')),
    retryProblem: (id) => send('POST', path('problems', id, 'retry')),
    approvalSetting: () => get(path('settings', 'approval')),
    saveApprovalSetting: (setting) => send('PUT', path('settings', 'approval'), { setting: setting }),
    learnings: () => get(path('learnings')),
    saveLearnings: (text) => send('PUT', path('learnings'), { text: text }),
    noteTime: () => get(path('settings', 'note_time')),
    saveNoteTime: (time) => send('PUT', path('settings', 'note_time'), { time: time }),
    digestSettings: () => get(path('settings', 'digest')),
    saveDigestSettings: (form) => send('PUT', path('settings', 'digest'), form),
    names: () => get(path('settings', 'names')),
    saveNames: (form) => send('PUT', path('settings', 'names'), form),
    agent: () => get(path('settings', 'agent')),
    saveAgent: (agentPath) => send('PUT', path('settings', 'agent'), { path: agentPath }),
    agentCheck: () => get(path('settings', 'agent', 'check')),
    notePrompt: () => get(path('note_prompt')),
    inboxAgent: () => get(path('settings', 'inbox_agent')),
    inboxAgentLog: () => get(path('settings', 'inbox_agent', 'log')),
    nightlyLog: () => get(path('settings', 'note_log')),
    saveInboxAgent: (text, adoptPractices) =>
      send(
        'PUT',
        path('settings', 'inbox_agent'),
        adoptPractices === undefined ? { text: text } : { text: text, adopt_practices: adoptPractices }
      ),
    resetInboxAgent: () => send('DELETE', path('settings', 'inbox_agent')),
    removeInboxPractice: (id) => send('DELETE', path('settings', 'inbox_agent', 'practices', id)),
    promptSuggestions: (page) => get(withPage(path('suggestions'), page)),
    promptSuggestion: (hash) => get(path('suggestions', hash)),
    suggestPrompt: (form) => send('POST', path('suggestions'), form),
    withdrawPromptSuggestion: (hash) => send('DELETE', path('suggestions', hash))
  };
}
