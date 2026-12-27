-- +goose Up
-- +goose StatementBegin
ALTER TABLE `events`
ADD INDEX `idx_events_chain_ids_emitted_block_id` (`chain_id`, `dest_chain_id`, `event`, `emitted_block_id`),
DROP INDEX `idx_events_chain_ids`,
ALGORITHM = INPLACE, LOCK = NONE;

-- +goose StatementEnd
-- +goose Down
-- +goose StatementBegin
ALTER TABLE `events`
ADD INDEX `idx_events_chain_ids` (`chain_id`, `dest_chain_id`, `event`),
DROP INDEX `idx_events_chain_ids_emitted_block_id`,
ALGORITHM = INPLACE, LOCK = NONE;
-- +goose StatementEnd
