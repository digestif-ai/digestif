-- D1 only: each founding's own identity (src/circles.ts, found), which the store a failed founding
-- discarded keeps as its closed mark (src/store.ts, discardIfEmpty). The registry delete that
-- undoes a founding matches this identity, so it removes that founding's row and never a later
-- founding's of the same root, whatever time either opened at. NULL on the home circle's row and on
-- a row founded before this migration, whose mark is its opened_at. DIG-762
ALTER TABLE hosted_circles ADD COLUMN founding TEXT;
