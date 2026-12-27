-- +goose Up
-- +goose StatementBegin
ALTER TABLE `events`
ADD INDEX `idx_events_chain_ids_emitted_block_id` (`chain_id`, `dest_chain_id`, `event`, `emitted_block_id`),
DROP INDEX `idx_events_chain_ids`,
DROP INDEX `message_owner_index`,
DROP INDEX `message_owner_event_type_index`,
DROP INDEX `message_owner_event_type_chain_id_index`,
DROP INDEX `message_owner_data_index`,
DROP INDEX `message_owner_event_type_data_index`,
DROP INDEX `message_owner_event_type_chain_id_data_index`,
DROP INDEX `data_index`,
DROP INDEX `msg_hash_index`,
DROP INDEX `events_name_cid_scid_bid`;

-- +goose StatementEnd
-- +goose Down
-- +goose StatementBegin
ALTER TABLE `events`
ADD INDEX `idx_events_chain_ids` (`chain_id`, `dest_chain_id`, `event`),
ADD INDEX `message_owner_index` (`message_owner`),
ADD INDEX `message_owner_event_type_index` (`message_owner`, `event_type`),
ADD INDEX `message_owner_event_type_chain_id_index` (`message_owner`, `event_type`, `chain_id`),
ADD INDEX `message_owner_data_index` (`message_owner`, `dest_owner_json`),
ADD INDEX `message_owner_event_type_data_index` (`message_owner`, `dest_owner_json`, `event_type`),
ADD INDEX `message_owner_event_type_chain_id_data_index` (`message_owner`, `dest_owner_json`, `event_type`, `chain_id`),
ADD INDEX `data_index` (`dest_owner_json`),
ADD INDEX `msg_hash_index` (`msg_hash`),
ADD INDEX `events_name_cid_scid_bid` (`name`, `chain_id`, `synced_chain_id`, `block_id`),
DROP INDEX `idx_events_chain_ids_emitted_block_id`;
-- +goose StatementEnd
