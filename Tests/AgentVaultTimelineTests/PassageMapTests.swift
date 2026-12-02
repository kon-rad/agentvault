import AgentVaultCore
import GRDB
import XCTest
@testable import AgentVaultTimeline

final class PassageMapTests: XCTestCase {
    func testInvalidToolVectorStillBelongsToAnIndexedSession() throws {
        let db = try VaultDatabase.inMemory()
        try db.dbPool.write { sql in
            try sql.execute(sql: """
                INSERT INTO sessions(key,harness,machine,native_id,started_at) VALUES ('s','hermes','test','s',0);
                INSERT INTO events(id,key,session_key,seq,ts,kind,text) VALUES (1,'t','s',1,1,'tool_call','call');
                INSERT INTO event_embeddings(event_id,session_key,chunk_index,content_hash,model,dims,vector,created_at)
                VALUES (1,'s',0,'hash','model',2,X'00',0);
                """)
        }
        let snapshot = try EmbeddingSpaceStore(db: db).overview()
        let map = PassageMap(snapshot)
        XCTAssertTrue(snapshot.hasToolRows)
        XCTAssertEqual(map.unembeddedSessions, 0)
        XCTAssertEqual(map.invalidCount, 1)
        XCTAssertEqual(map.all.sessionCount, 0)
    }

    func testToolToggleReusesCoordinatesAndReportsVisibleCounts() throws {
        let db = try VaultDatabase.inMemory()
        try db.dbPool.write { sql in
            try sql.execute(sql: """
                INSERT INTO sessions(key,harness,machine,native_id,started_at)
                VALUES ('one','codex','test','one',0),('two','hermes','test','two',0),('empty','hermes','test','empty',0);
                INSERT INTO events(id,key,session_key,seq,ts,kind,text)
                VALUES (1,'e1','one',1,1,'user','question'),(2,'e2','two',1,1,'tool_call','call'),
                       (3,'e3','two',2,2,'tool_result','result');
                INSERT INTO event_embeddings(id,event_id,session_key,chunk_index,content_hash,model,dims,vector,created_at)
                SELECT id,id,session_key,0,'hash-'||id,'model',2,X'003C0000',1 FROM events;
                """)
        }
        let snapshot = try EmbeddingSpaceStore(db: db).overview()
        let map = PassageMap(snapshot)
        XCTAssertEqual(map.all.ids, [1, 2, 3])
        XCTAssertEqual(map.all.sessionCount, 2)
        XCTAssertEqual(map.all.harnesses, ["codex", "hermes"])
        XCTAssertEqual(map.unembeddedSessions, 1)
        let visible = try XCTUnwrap(map.withoutTools)
        XCTAssertEqual(visible.ids, [1])
        XCTAssertEqual(visible.sessionCount, 1)
        XCTAssertEqual(visible.harnesses, ["codex"])
        XCTAssertEqual(visible.points.first?.position, map.all.points.first?.position)
        XCTAssertEqual(map.all.points.first?.position, map.all.points.last?.position)
    }
}
