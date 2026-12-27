-- +goose Up
-- +goose StatementBegin
UPDATE `nft_balances` b
JOIN (
    SELECT MIN(`id`) AS `id`, SUM(`amount`) AS `amount`
    FROM `nft_balances`
    GROUP BY `address`, `contract_address`, `token_id`, `chain_id`
    HAVING COUNT(*) > 1
) d ON b.`id` = d.`id`
SET b.`amount` = d.`amount`;
-- +goose StatementEnd
-- +goose StatementBegin
DELETE b FROM `nft_balances` b
JOIN (
    SELECT MIN(`id`) AS `id`, `address`, `contract_address`, `token_id`, `chain_id`
    FROM `nft_balances`
    GROUP BY `address`, `contract_address`, `token_id`, `chain_id`
    HAVING COUNT(*) > 1
) d ON b.`address` = d.`address`
    AND b.`contract_address` = d.`contract_address`
    AND b.`token_id` = d.`token_id`
    AND b.`chain_id` = d.`chain_id`
    AND b.`id` > d.`id`;
-- +goose StatementEnd
-- +goose StatementBegin
ALTER TABLE `nft_balances`
MODIFY COLUMN `token_id` VARCHAR(78) NOT NULL,
MODIFY COLUMN `amount` VARCHAR(79) DEFAULT NULL,
ADD UNIQUE INDEX `nft_balances_unique` (`address`, `contract_address`, `token_id`, `chain_id`),
DROP INDEX `address_contract_address_token_id_and_chain_id_index`;
-- +goose StatementEnd

-- +goose Down
-- Without strict mode, MySQL would cut values that have more than 65 digits.
-- +goose StatementBegin
SET SESSION sql_mode = CONCAT(@@SESSION.sql_mode, ',STRICT_ALL_TABLES');
-- +goose StatementEnd
-- +goose StatementBegin
ALTER TABLE `nft_balances`
MODIFY COLUMN `token_id` DECIMAL(65, 0) NOT NULL,
MODIFY COLUMN `amount` DECIMAL(65, 0) DEFAULT NULL,
ADD INDEX `address_contract_address_token_id_and_chain_id_index` (`address`, `contract_address`, `token_id`, `chain_id`),
DROP INDEX `nft_balances_unique`;
-- +goose StatementEnd
