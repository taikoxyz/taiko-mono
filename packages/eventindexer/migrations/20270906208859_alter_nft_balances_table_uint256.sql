-- +goose Up
-- +goose StatementBegin
ALTER TABLE `nft_balances`
MODIFY COLUMN `token_id` VARCHAR(78) NOT NULL,
MODIFY COLUMN `amount` VARCHAR(255) DEFAULT NULL;

-- +goose StatementEnd
-- +goose Down
-- Without strict mode, MySQL would cut values that have more than 65 digits.
-- +goose StatementBegin
SET SESSION sql_mode = CONCAT(@@SESSION.sql_mode, ',STRICT_ALL_TABLES');
-- +goose StatementEnd
-- +goose StatementBegin
ALTER TABLE `nft_balances`
MODIFY COLUMN `token_id` DECIMAL(65, 0) NOT NULL,
MODIFY COLUMN `amount` DECIMAL(65, 0) DEFAULT NULL;
-- +goose StatementEnd
