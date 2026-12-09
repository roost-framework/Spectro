import Foundation
import Testing
@testable import Spectro
@testable import SpectroCommon

@Suite("SQL Statement Parser")
struct SQLStatementParserTests {
    @Test("Quoted identifiers and escape strings preserve their semicolons")
    func quotedBoundaries() throws {
        let statements = try SQLStatementParser.parse(#"SELECT E'can\'t;stop'; SELECT "a;--/*b"; SELECT 3;"#)
        #expect(statements.count == 3)
        #expect(statements.first == #"SELECT E'can\'t;stop';"#)
        #expect(statements[1] == #"SELECT "a;--/*b";"#)
    }

    @Test("Nested comments separate tokens; bind parameters are not dollar quotes")
    func commentBoundaries() throws {
        let statements = try SQLStatementParser.parse("SELECT/* outer /* inner */ rest */1; SELECT $1 + $2; SELECT 3;")
        #expect(statements == ["SELECT 1;", "SELECT $1 + $2;", "SELECT 3;"])
    }

    @Test("Parses simple semicolon-separated statements")
    func simpleParsing() throws {
        let sql = """
        CREATE TABLE users (id SERIAL);
        INSERT INTO users DEFAULT VALUES;
        """

        let statements = try SQLStatementParser.parse(sql)
        #expect(statements.count == 2)
        #expect(statements[0].contains("CREATE TABLE"))
        #expect(statements[1].contains("INSERT INTO"))
    }

    @Test("Preserves dollar-quoted function bodies")
    func complexFunctionParsing() throws {
        let sql = """
        CREATE OR REPLACE FUNCTION update_timestamp()
        RETURNS TRIGGER AS $$
        BEGIN
            NEW.updated_at = CURRENT_TIMESTAMP;
            RETURN NEW;
        END;
        $$ language 'plpgsql';
        """

        let statements = try SQLStatementParser.parse(sql)
        #expect(statements.count == 1)
        #expect(statements[0].contains("CREATE OR REPLACE FUNCTION"))
        #expect(statements[0].contains("RETURN NEW;"))
    }

    @Test("Handles mixed regular and dollar-quoted statements")
    func mixedStatements() throws {
        let sql = """
        CREATE TABLE test (id SERIAL);
        CREATE OR REPLACE FUNCTION test_func()
        RETURNS TRIGGER AS $$
        BEGIN
            NEW.updated_at = CURRENT_TIMESTAMP;
            RETURN NEW;
        END;
        $$ language 'plpgsql';
        CREATE TRIGGER update_trigger BEFORE UPDATE ON test FOR EACH ROW EXECUTE FUNCTION test_func();
        """

        let statements = try SQLStatementParser.parse(sql)
        #expect(statements.count == 3)
    }

    @Test("BEGIN ATOMIC bodies keep their semicolons, CASE ... END included")
    func atomicBodies() throws {
        let function = "CREATE FUNCTION add_one(i int) RETURNS int LANGUAGE SQL BEGIN ATOMIC SELECT i + 1; END;"
        #expect(try SQLStatementParser.parse(function + " SELECT 2;") == [function, "SELECT 2;"])

        let nested = """
            create or replace procedure p(x int) language sql begin/* c */
            -- end;
            atomic
              insert into t values (case when x > 0 then 1 else case x when 0 then 0 end end);
              select 1 as "end;", t.end, 'end;' from t;
              UPDATE t SET v = CASE WHEN v IS NULL THEN 0 END;
            END;
            """
        let statements = try SQLStatementParser.parse(nested + "\nSELECT 3;")
        #expect(statements.count == 2)
        #expect(statements.first?.hasSuffix("END;") == true)
        #expect(statements.last == "SELECT 3;")
    }

    @Test("Semicolons inside parentheses do not end a statement")
    func parenthesizedSemicolons() throws {
        let rule = "CREATE RULE r AS ON INSERT TO t DO ALSO (INSERT INTO log VALUES (1); UPDATE counters SET n = n + 1);"
        #expect(try SQLStatementParser.parse(rule + " SELECT 2;") == [rule, "SELECT 2;"])
    }

    @Test("Transaction control and keywords in quotes or comments still split")
    func plainBoundaries() throws {
        #expect(try SQLStatementParser.parse("BEGIN; SELECT 1; END;") == ["BEGIN;", "SELECT 1;", "END;"])
        #expect(try SQLStatementParser.parse("BEGIN WORK; SELECT 'begin atomic'; COMMIT;").count == 3)
        #expect(try SQLStatementParser.parse("SELECT \"begin\" atomic; SELECT 2;").count == 2)
        #expect(try SQLStatementParser.parse("SELECT 1 -- begin atomic\n; SELECT /* ( */ 2; SELECT ')';").count == 3)
        #expect(try SQLStatementParser.parse("SELECT CASE WHEN true THEN 1 END; SELECT 2;").count == 2)
    }

    @Test("Claimed quoting cases split where PostgreSQL does")
    func quotingClaims() throws {
        #expect(try SQLStatementParser.parse(#"SELECT E'a\\'; SELECT 'C:\'; SELECT 'it''s;'; SELECT e'\';';"#)
            == [#"SELECT E'a\\';"#, #"SELECT 'C:\';"#, "SELECT 'it''s;';", #"SELECT e'\';';"#])
        #expect(try SQLStatementParser.parse(#"SELECT "a""b;"; SELECT 2;"#) == [#"SELECT "a""b;";"#, "SELECT 2;"])
        let tagged = "DO $fn$ BEGIN PERFORM $$;$$; END $fn$;"
        #expect(try SQLStatementParser.parse(tagged + " SELECT $1;") == [tagged, "SELECT $1;"])
        #expect(try SQLStatementParser.parse("SELECT 1/* a /* b; */ c; */; SELECT 2;") == ["SELECT 1;", "SELECT 2;"])
        #expect(try SQLStatementParser.parse("SELECT 1 -- x\n; SELECT a$$b FROM t;") == ["SELECT 1;", "SELECT a$$b FROM t;"])
    }

    @Test("Empty input returns no statements")
    func emptyInput() throws {
        let statements = try SQLStatementParser.parse("")
        #expect(statements.isEmpty)
    }

    @Test("Whitespace-only input returns no statements")
    func whitespaceOnly() throws {
        let statements = try SQLStatementParser.parse("   \n\t  ")
        #expect(statements.isEmpty)
    }
}
