-- More bill types: water, transport (tolls and transit cards), government
-- payments (Remita and tax) and insurance.
alter table bill_payments drop constraint bill_payments_category_check;
alter table bill_payments add constraint bill_payments_category_check
    check (category in ('airtime', 'data', 'electricity', 'tv', 'internet', 'education', 'betting',
                        'water', 'transport', 'government', 'insurance'));
