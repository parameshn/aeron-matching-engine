package engine;

import org.junit.jupiter.api.Test;

import java.util.List;

import static org.junit.jupiter.api.Assertions.assertEquals;

/**
 * Replays the three OrderClient runs recorded on the three-node cluster
 * (docs/evidence) into a plain OrderBook and checks the book hash after every
 * order. No cluster is involved, so it runs on every build.
 */
class ClusterScenarioGoldenTest {

    // The three orders OrderClient sends in one run.
    private static final List<NewOrder> ONE_RUN = List.of(
            new NewOrder(1, Side.SELL, 100, 5),
            new NewOrder(2, Side.BUY, 105, 3),
            new NewOrder(3, Side.BUY, 105, 4));

    // Book hashes printed by all three nodes in docs/evidence (v4.0 hash, before permanent ids).
    private static final String[] EXPECTED = {
            "5e03fffffe8409a6", "5e03fffffe8409a3", "5e03fffffe84ef3b",
            "5e03fffffe8409a4", "0003ffffffffffe5", "5e03fffffe84ef3d",
            "5e03fffffe8409a2", "5e03fffffe847adc", "bc03eb1bdfd516b4"
    };

    @Test
    void threeClientRunsGiveTheHashesRecordedOnTheCluster() {
        var book = new OrderBook();
        int entry = 0;
        for (int run = 0; run < 3; run++) {
            for (NewOrder order : ONE_RUN) {
                book.submit(order);
                assertEquals(EXPECTED[entry], String.format("%016x", book.stateHash()),
                        "after entry " + (entry + 1));
                entry++;
            }
        }
    }
}
