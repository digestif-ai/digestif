import { questionParams, type QuestionView } from './questions.ts';

/** Every page address in one place, so list rows and breadcrumbs agree. */
const seg = (s: string): string => encodeURIComponent(s);

export const href = {
  feed: (): string => '/feed',
  /** A message; a note is approved on its own (ISS-47299), so `version` names the version read. */
  message: (hash: string, version?: string): string => '/feed/' + seg(hash) + (version === undefined ? '' : '?version=' + seg(version)),
  /**
   * Every message of one Feed thread, oldest first (ISS-85464). [at] is the created_at of its latest
   * message, so a thread More brought into the Feed is read from there rather than from the newest page (DIG-213).
   */
  feedThread: (key: string, at?: string): string => '/feed/threads/' + seg(key) + (at === undefined ? '' : '?at=' + seg(at)),
  /** The form that posts to the whole circle as the person. */
  post: (): string => '/feed/new',
  /** The Inbox: every item the member wrote and every item addressed to them (DES-51007), in the view and From picked (DIG-128). */
  inbox: (view: { state?: string | undefined; from?: string | undefined } = {}): string => {
    const params = new URLSearchParams();
    if (view.state !== undefined) params.set('state', view.state);
    if (view.from !== undefined) params.set('from', view.from);
    const q = params.toString();
    return '/inbox' + (q === '' ? '' : '?' + q);
  },
  item: (id: string): string => '/inbox/' + seg(id),
  /** Every item of one Inbox thread, oldest first (ISS-85464). */
  itemThread: (key: string): string => '/inbox/threads/' + seg(key),
  newItem: (): string => '/inbox/new',
  /** The Ideas list, in the sort and the author and adopter filters picked (DIG-815). */
  ideas: (view: { sort?: string | undefined; author?: string | undefined; adopter?: string | undefined } = {}): string => {
    const params = new URLSearchParams();
    if (view.sort !== undefined) params.set('sort', view.sort);
    if (view.author !== undefined) params.set('author', view.author);
    if (view.adopter !== undefined) params.set('adopter', view.adopter);
    const q = params.toString();
    return '/ideas' + (q === '' ? '' : '?' + q);
  },
  idea: (key: string): string => '/ideas/' + seg(key),
  /** The questions list (DIG-800), through the filters of [view] (DIG-802). */
  questions: (view: Partial<QuestionView> = {}): string => {
    const q = questionParams(view).toString();
    return '/questions' + (q === '' ? '' : '?' + q);
  },
  question: (id: string): string => '/questions/' + seg(id),
  members: (): string => '/members',
  /** The invite email an admin writes; every admin signs it before it is sent (DES-85466). */
  invite: (): string => '/members/invite',
  /** The invite page, filled for a member who lost their machine and recovery phrase. */
  reinvite: (identity: string): string => '/members/invite?replaces=' + seg(identity),
  member: (identity: string): string => '/members/' + seg(identity),
  memberDevices: (identity: string): string => '/members/' + seg(identity) + '/devices',
  memberRecent: (identity: string): string => '/members/' + seg(identity) + '/recent',
  /** Settings is one page; each of its sections has an edit page under it. */
  settings: (): string => '/settings',
  sourcesEdit: (): string => '/settings/sources',
  settingsRepositories: (status?: string): string => '/settings/repositories/edit' + (status === undefined ? '' : '?status=' + seg(status)),
  briefEdit: (): string => '/settings/brief',
  rulesEdit: (): string => '/settings/rules',
  learningsEdit: (): string => '/settings/learnings',
  denyList: (): string => '/settings/deny',
  deny: (id: string): string => '/settings/deny/' + seg(id),
  /** Approval on Settings; `auto_approve` opens it with that choice selected and saves nothing. */
  approvalEdit: (setting?: 'auto_approve'): string => '/settings/approval' + (setting === undefined ? '' : '?setting=' + setting),
  namesEdit: (): string => '/settings/names',
  agentEdit: (): string => '/settings/agent',
  /** What the member's agent does with everything that reaches them (ISS-52611). */
  inboxAgent: (): string => '/settings/inbox-agent',
  inboxAgentEdit: (): string => '/settings/inbox-agent/edit',
  inboxAgentLog: (): string => '/settings/inbox-agent/log',
  /** The nightly note's log, and why the last note could not be written, checked or sent (DIG-484). */
  noteLog: (): string => '/settings/note-log',
  noteTimeEdit: (): string => '/settings/note-time',
  digestEdit: (): string => '/settings/digest',
  quietHours: (): string => '/settings/quiet-hours',
  /** The circle's nightly note prompt and every suggestion to change it (ISS-51009). */
  notePrompt: (): string => '/settings/note-prompt',
  suggestPrompt: (): string => '/settings/note-prompt/new',
  promptSuggestion: (hash: string): string => '/settings/note-prompt/' + seg(hash),
  phones: (): string => '/settings/phones',
  phoneNew: (): string => '/settings/phones/new',
  /** One phone; its Remove is a mode of this page. */
  phoneDetail: (key: string): string => '/settings/phones/' + seg(key),
  /** A note is read, approved and edited on its message (ISS-47299). */
  note: (id: string, version?: string): string => '/feed/' + seg(id) + (version === undefined ? '' : '?version=' + seg(version)),
  /** What each release changed, from the node's own build (DIG-128). */
  changelog: (): string => '/changelog',
  /** While Paused the whole app is this page. */
  paused: (): string => '/paused',
  /** The phone web app, which the mailing relay serves on its own origin. */
  phone: (): string => '/app',
  phoneItem: (hash: string): string => '/app/items/' + seg(hash),
  phonePair: (): string => '/app/pair'
};
