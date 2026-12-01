-- Запускати в окремій базі після lab03-schema.sql. Наприкінці дані зберігаються.
SET search_path = library03, pg_catalog;

BEGIN;
INSERT INTO authors(code, name) VALUES ('LES','Леся Українка'), ('FR','Іван Франко');
INSERT INTO books(author_code, title, isbn, copies)
VALUES ('LES','Лісова пісня','9780000000001',1), ('FR','Захар Беркут','9780000000002',2);
INSERT INTO readers(name, email)
VALUES ('Олена','olena@example.test'), ('Марко','marko@example.test');
CALL reserve_book(1,1);
CALL issue_book(1,1);
COMMIT;
SELECT * FROM inventory ORDER BY id;

BEGIN;
UPDATE authors SET code='UKR' WHERE code='LES';
SAVEPOINT before_edit;
UPDATE books SET title='Тимчасова назва' WHERE id=1;
ROLLBACK TO SAVEPOINT before_edit;
COMMIT;
SELECT id, author_code, title, version FROM books ORDER BY id;

BEGIN;
CALL enqueue_return(1, clock_timestamp());
COMMIT;
-- Цю ж функцію періодично викликає run-worker.ps1.
SELECT run_due_returns() AS processed;
SELECT run_due_returns() AS processed_again;
SELECT * FROM inventory ORDER BY id;

-- Зміна назви та компенсація. Запис про відновлення теж потрапляє в аудит.
BEGIN;
UPDATE books SET title='Лісова пісня — чернетка' WHERE id=1;
SELECT revert_book_title(1, transaction_timestamp(), clock_timestamp() + interval '1 second') AS restored_version;
COMMIT;
SELECT table_name, row_id, operation, old_data->>'title' AS old_title,
       new_data->>'title' AS new_title
FROM changes_between(current_date::timestamptz, clock_timestamp() + interval '1 second')
WHERE table_name='books' ORDER BY id;

-- Перевірка каскадного DELETE через бронювання без видачі.
BEGIN;
CALL reserve_book(2,2);
DELETE FROM books WHERE id=2;
SELECT count(*) AS reservations_after_delete FROM reservations WHERE book_id=2;
ROLLBACK;

