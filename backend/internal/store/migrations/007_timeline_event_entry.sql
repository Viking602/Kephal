-- Original sequence of the timeline entry changed by a runtime event.
-- Zero denotes an entry created by this event. NULL denotes an event
-- whose effects require an authoritative snapshot of the thread.
ALTER TABLE events ADD COLUMN entry_seq INTEGER;
