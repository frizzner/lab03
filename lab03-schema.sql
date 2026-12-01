BEGIN;
CREATE SCHEMA library03;
REVOKE ALL ON SCHEMA library03 FROM PUBLIC;
SET LOCAL search_path = library03, pg_catalog;

CREATE TABLE authors (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code text NOT NULL UNIQUE,
    name text NOT NULL CHECK (btrim(name) <> ''),
    version integer NOT NULL DEFAULT 1
);
CREATE TABLE books (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    author_code text NOT NULL REFERENCES authors(code) ON UPDATE CASCADE ON DELETE RESTRICT,
    title text NOT NULL CHECK (btrim(title) <> ''),
    isbn text NOT NULL UNIQUE CHECK (isbn ~ '^[0-9]{13}$'),
    copies integer NOT NULL CHECK (copies > 0),
    version integer NOT NULL DEFAULT 1
);
CREATE TABLE readers (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name text NOT NULL CHECK (btrim(name) <> ''),
    email text NOT NULL UNIQUE,
    version integer NOT NULL DEFAULT 1
);
CREATE TABLE loans (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    book_id integer NOT NULL REFERENCES books ON DELETE RESTRICT,
    reader_id integer NOT NULL REFERENCES readers ON DELETE RESTRICT,
    issued_at date NOT NULL DEFAULT current_date,
    due_on date NOT NULL CHECK (due_on >= issued_at),
    returned_on date CHECK (returned_on >= issued_at),
    version integer NOT NULL DEFAULT 1
);
CREATE UNIQUE INDEX one_open_loan_per_reader_book
    ON loans(book_id, reader_id) WHERE returned_on IS NULL;
CREATE TABLE reservations (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    book_id integer NOT NULL REFERENCES books ON DELETE CASCADE,
    reader_id integer NOT NULL REFERENCES readers ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','fulfilled','cancelled')),
    version integer NOT NULL DEFAULT 1
);
CREATE UNIQUE INDEX one_active_reservation
    ON reservations(book_id, reader_id) WHERE status = 'active';

CREATE TABLE audit_log (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    table_name text NOT NULL,
    row_id integer NOT NULL,
    operation text NOT NULL,
    old_data jsonb,
    new_data jsonb,
    changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    changed_by name NOT NULL DEFAULT session_user
);
CREATE INDEX audit_period ON audit_log (changed_at, id);
CREATE INDEX audit_entity ON audit_log (table_name, row_id, id);
CREATE FUNCTION set_revision() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        NEW.version := 1;
    ELSE
        NEW.version := OLD.version + 1;
    END IF;
    RETURN NEW;
END;
$$;
CREATE FUNCTION audit_change() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog AS $$
BEGIN
    INSERT INTO library03.audit_log(table_name, row_id, operation, old_data, new_data)
    VALUES (TG_TABLE_NAME, COALESCE(NEW.id, OLD.id), TG_OP,
            CASE WHEN TG_OP <> 'INSERT' THEN to_jsonb(OLD) END,
            CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) END);
    RETURN NULL;
END;
$$;
DO $$
DECLARE name text;
BEGIN
    FOREACH name IN ARRAY ARRAY['authors','books','readers','loans','reservations']
    LOOP
        EXECUTE format('CREATE TRIGGER revision BEFORE INSERT OR UPDATE ON library03.%I
                        FOR EACH ROW EXECUTE FUNCTION library03.set_revision()', name);
        EXECUTE format('CREATE TRIGGER audit AFTER INSERT OR UPDATE OR DELETE ON library03.%I
                        FOR EACH ROW EXECUTE FUNCTION library03.audit_change()', name);
    END LOOP;
END;
$$;

CREATE VIEW inventory AS
SELECT b.id, b.title, b.copies, b.copies - count(l.id) AS available
FROM books b LEFT JOIN loans l ON l.book_id = b.id AND l.returned_on IS NULL
GROUP BY b.id, b.title, b.copies;

-- Усі операції з видачею та бронюванням спершу блокують відповідну книгу.
CREATE PROCEDURE reserve_book(p_book integer, p_reader integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, library03 AS $$
BEGIN
    PERFORM 1 FROM books WHERE id = p_book FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Unknown book'; END IF;
    IF EXISTS (SELECT 1 FROM loans WHERE book_id = p_book
              AND reader_id = p_reader AND returned_on IS NULL) THEN
        RAISE EXCEPTION 'Reader already has this book';
    END IF;
    UPDATE books SET version = version + 1 WHERE id = p_book;
    INSERT INTO reservations(book_id, reader_id) VALUES (p_book, p_reader);
END;
$$;
CREATE PROCEDURE issue_book(p_book integer, p_reader integer, p_days integer DEFAULT 14)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, library03 AS $$
DECLARE stock integer;
DECLARE next_reader integer;
BEGIN
    IF p_days IS NULL OR p_days NOT BETWEEN 1 AND 90 THEN
        RAISE EXCEPTION 'Loan must last 1 to 90 days';
    END IF;
    SELECT copies INTO stock FROM books WHERE id = p_book FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Unknown book'; END IF;
    IF (SELECT count(*) FROM loans WHERE book_id = p_book AND returned_on IS NULL) >= stock THEN
        RAISE EXCEPTION 'No copies available';
    END IF;
    SELECT reader_id INTO next_reader FROM reservations
    WHERE book_id = p_book AND status = 'active' ORDER BY created_at, id LIMIT 1;
    IF next_reader IS NOT NULL AND next_reader <> p_reader THEN
        RAISE EXCEPTION 'Book reserved for another reader';
    END IF;
    -- Зміна ревізії серіалізує конкурентні видачі також під REPEATABLE READ.
    UPDATE books SET version = version + 1 WHERE id = p_book;
    INSERT INTO loans(book_id, reader_id, due_on)
    VALUES (p_book, p_reader, current_date + p_days);
    UPDATE reservations SET status = 'fulfilled'
    WHERE book_id = p_book AND reader_id = p_reader AND status = 'active';
END;
$$;
CREATE PROCEDURE return_book(p_loan integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, library03 AS $$
DECLARE target_book integer;
BEGIN
    SELECT book_id INTO target_book FROM loans WHERE id = p_loan;
    IF NOT FOUND THEN RAISE EXCEPTION 'Unknown loan'; END IF;
    PERFORM 1 FROM books WHERE id = target_book FOR UPDATE;
    UPDATE loans SET returned_on = current_date WHERE id = p_loan AND returned_on IS NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'Loan already closed'; END IF;
END;
$$;

-- Черга відкладених повернень. Один job на одну видачу.
CREATE TABLE return_jobs (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    loan_id integer NOT NULL UNIQUE REFERENCES loans ON DELETE RESTRICT,
    run_after timestamptz NOT NULL,
    done_at timestamptz
);
CREATE INDEX pending_jobs ON return_jobs(run_after, id) WHERE done_at IS NULL;
CREATE PROCEDURE enqueue_return(p_loan integer, p_when timestamptz)
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, library03 AS $$
    INSERT INTO return_jobs(loan_id, run_after) VALUES (p_loan, p_when)
    ON CONFLICT (loan_id) DO NOTHING;
$$;
CREATE FUNCTION run_due_returns(p_limit integer DEFAULT 20) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, library03 AS $$
DECLARE job record;
DECLARE finished integer := 0;
BEGIN
    IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN
        RAISE EXCEPTION 'Batch must contain 1 to 100 jobs';
    END IF;
    FOR job IN
        SELECT j.id, j.loan_id, l.book_id FROM return_jobs j JOIN loans l ON l.id=j.loan_id
        WHERE j.done_at IS NULL AND j.run_after <= clock_timestamp()
        ORDER BY j.run_after, j.id LIMIT p_limit
        FOR UPDATE OF j SKIP LOCKED
    LOOP
        PERFORM 1 FROM books WHERE id = job.book_id FOR UPDATE;
        UPDATE loans SET returned_on = current_date
        WHERE id = job.loan_id AND returned_on IS NULL;
        UPDATE return_jobs SET done_at = clock_timestamp() WHERE id = job.id;
        finished := finished + 1;
    END LOOP;
    RETURN finished;
END;
$$;

CREATE FUNCTION changes_between(p_from timestamptz, p_to timestamptz)
RETURNS SETOF audit_log LANGUAGE sql STABLE SET search_path = pg_catalog, library03 AS $$
    SELECT * FROM audit_log WHERE changed_at >= p_from AND changed_at < p_to
    ORDER BY changed_at, id;
$$;

-- Компенсація змін назви для конкретної книги за часовий інтервал.
CREATE FUNCTION revert_book_title(p_book integer, p_from timestamptz, p_to timestamptz)
RETURNS integer LANGUAGE plpgsql SET search_path = pg_catalog, library03 AS $$
DECLARE before_title text;
DECLARE last_id bigint;
DECLARE last_change bigint;
DECLARE new_version integer;
BEGIN
    IF p_from IS NULL OR p_to IS NULL OR p_from >= p_to THEN
        RAISE EXCEPTION 'Invalid time interval';
    END IF;
    PERFORM 1 FROM books WHERE id = p_book FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Unknown book'; END IF;
    SELECT old_data->>'title' INTO before_title FROM audit_log
    WHERE table_name = 'books' AND row_id = p_book AND operation = 'UPDATE'
      AND changed_at >= p_from AND changed_at < p_to
      AND old_data->>'title' IS DISTINCT FROM new_data->>'title'
    ORDER BY id LIMIT 1;
    IF NOT FOUND THEN RAISE EXCEPTION 'No title changes in interval'; END IF;
    SELECT max(id) INTO last_id FROM audit_log
    WHERE table_name = 'books' AND row_id = p_book
      AND operation = 'UPDATE' AND old_data->>'title' IS DISTINCT FROM new_data->>'title';
    SELECT max(id) INTO last_change FROM audit_log
    WHERE table_name = 'books' AND row_id = p_book
      AND operation = 'UPDATE' AND old_data->>'title' IS DISTINCT FROM new_data->>'title'
      AND changed_at >= p_from AND changed_at < p_to;
    IF last_id <> last_change THEN RAISE EXCEPTION 'A newer title change exists'; END IF;
    UPDATE books SET title = before_title WHERE id = p_book RETURNING version INTO new_version;
    RETURN new_version;
END;
$$;

CREATE ROLE lab03_reader NOLOGIN;
CREATE ROLE lab03_operator NOLOGIN;
CREATE ROLE lab03_worker NOLOGIN;
REVOKE EXECUTE ON ALL ROUTINES IN SCHEMA library03 FROM PUBLIC;
GRANT USAGE ON SCHEMA library03 TO lab03_reader, lab03_operator, lab03_worker;
GRANT SELECT ON inventory TO lab03_reader, lab03_operator;
GRANT EXECUTE ON PROCEDURE reserve_book(integer, integer), issue_book(integer, integer, integer),
    return_book(integer), enqueue_return(integer, timestamptz) TO lab03_operator;
GRANT EXECUTE ON FUNCTION run_due_returns(integer) TO lab03_worker;
COMMIT;


