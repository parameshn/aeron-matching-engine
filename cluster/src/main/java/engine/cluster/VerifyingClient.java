package engine.cluster;

import engine.Event;
import engine.NewOrder;
import engine.OrderBook;
import engine.Side;
import engine.codec.CancelOrderEncoder;
import engine.codec.ExecutionReportDecoder;
import engine.codec.MessageHeaderDecoder;
import engine.codec.MessageHeaderEncoder;
import engine.codec.NewOrderEncoder;
import engine.codec.OrderSide;
import io.aeron.cluster.client.AeronCluster;
import io.aeron.cluster.client.EgressListener;
import io.aeron.driver.MediaDriver;
import io.aeron.driver.ThreadingMode;
import io.aeron.logbuffer.Header;
import io.aeron.samples.cluster.ClusterConfig;
import org.agrona.DirectBuffer;
import org.agrona.ExpandableArrayBuffer;

import java.util.ArrayList;
import java.util.List;
import java.util.Random;
import java.util.concurrent.TimeUnit;

/**
 * Sends a seeded stream of orders and cancels one at a time and checks every reply against
 * a plain local OrderBook. Usage: {@code VerifyingClient <seed> <from> <to>}.
 * The cluster must already hold the state after ops [0, from).
 * The stream is the same generator as ReplayDeterminismTest.
 */
public final class VerifyingClient implements EgressListener {

    private record Op(boolean cancel, long id, Side side, long price, long quantity) {}

    private static final long TIMEOUT_NANOS = TimeUnit.SECONDS.toNanos(10);

    private final MessageHeaderDecoder headerDecoder = new MessageHeaderDecoder();
    private final ExecutionReportDecoder reportDecoder = new ExecutionReportDecoder();
    private final MessageHeaderEncoder headerEncoder = new MessageHeaderEncoder();
    private final NewOrderEncoder orderEncoder = new NewOrderEncoder();
    private final CancelOrderEncoder cancelEncoder = new CancelOrderEncoder();
    private final ExpandableArrayBuffer buffer = new ExpandableArrayBuffer(256);
    private final List<Event> received = new ArrayList<>();

    @Override
    public void onMessage(
            long clusterSessionId, long timestamp,
            DirectBuffer buf, int offset, int length, Header header) {
        int pos = offset;
        final int end = offset + length;
        while (pos < end) {
            headerDecoder.wrap(buf, pos);
            reportDecoder.wrap(buf, pos + headerDecoder.encodedLength(),
                    headerDecoder.blockLength(), headerDecoder.version());
            received.add(new Event(
                    Event.Type.valueOf(reportDecoder.type().name()),
                    reportDecoder.orderId(), reportDecoder.counterpartyId(),
                    reportDecoder.price(), reportDecoder.quantity()));
            pos += headerDecoder.encodedLength() + headerDecoder.blockLength();
        }
    }

    private static List<Op> generate(long seed, int count) {
        final Random random = new Random(seed);
        final List<Op> ops = new ArrayList<>(count);
        long nextId = 1;
        for (int i = 0; i < count; i++) {
            if (nextId > 1 && random.nextInt(5) == 0) {
                ops.add(new Op(true, 1 + random.nextInt((int) nextId - 1), null, 0, 0));
            } else {
                final Side side = random.nextBoolean() ? Side.BUY : Side.SELL;
                ops.add(new Op(false, nextId++, side, 95 + random.nextInt(11), 1 + random.nextInt(10)));
            }
        }
        return ops;
    }

    private static List<Event> apply(OrderBook book, Op op) {
        return op.cancel()
                ? book.cancel(op.id())
                : book.submit(new NewOrder(op.id(), op.side(), op.price(), op.quantity()));
    }

    private int encode(Op op) {
        if (op.cancel()) {
            cancelEncoder.wrapAndApplyHeader(buffer, 0, headerEncoder).orderId(op.id());
            return MessageHeaderEncoder.ENCODED_LENGTH + cancelEncoder.encodedLength();
        }
        orderEncoder.wrapAndApplyHeader(buffer, 0, headerEncoder)
                .orderId(op.id())
                .side(op.side() == Side.BUY ? OrderSide.BUY : OrderSide.SELL)
                .price(op.price())
                .quantity(op.quantity());
        return MessageHeaderEncoder.ENCODED_LENGTH + orderEncoder.encodedLength();
    }

    private boolean verifyOne(AeronCluster cluster, Op op, List<Event> expected) {
        received.clear();
        final int length = encode(op);
        final long deadline = System.nanoTime() + TIMEOUT_NANOS;

        while (cluster.offer(buffer, 0, length) < 0) {
            cluster.pollEgress();
            if (System.nanoTime() > deadline) {
                System.out.println("TIMEOUT offering " + op);
                return false;
            }
            Thread.yield();
        }
        while (received.size() < expected.size()) {
            if (cluster.pollEgress() == 0) {
                Thread.yield();
            }
            if (System.nanoTime() > deadline) {
                System.out.println("TIMEOUT waiting for reports for " + op);
                System.out.println("  expected: " + expected);
                System.out.println("  received: " + received);
                return false;
            }
        }
        if (!received.equals(expected)) {
            System.out.println("MISMATCH for " + op);
            System.out.println("  expected: " + expected);
            System.out.println("  received: " + received);
            return false;
        }
        return true;
    }

    public static void main(String[] args) {
        final long seed = Long.parseLong(args[0]);
        final int from = Integer.parseInt(args[1]);
        final int to = Integer.parseInt(args[2]);

        final List<Op> ops = generate(seed, to);
        final OrderBook reference = new OrderBook();
        for (int i = 0; i < from; i++) {
            apply(reference, ops.get(i));   // fast-forward: nothing is sent
        }

        final VerifyingClient client = new VerifyingClient();
        final String ingressEndpoints = ClusterConfig.ingressEndpoints(
                ClusterNode.HOSTNAMES, ClusterNode.PORT_BASE, ClusterConfig.CLIENT_FACING_PORT_OFFSET);

        int verified = 0;
        boolean ok = true;
        try (MediaDriver driver = MediaDriver.launchEmbedded(new MediaDriver.Context()
                     .threadingMode(ThreadingMode.SHARED)
                     .dirDeleteOnStart(true)
                     .dirDeleteOnShutdown(true));
             AeronCluster cluster = AeronCluster.connect(new AeronCluster.Context()
                     .egressListener(client)
                     .egressChannel("aeron:udp?endpoint=localhost:0")
                     .aeronDirectoryName(driver.aeronDirectoryName())
                     .ingressChannel("aeron:udp")
                     .ingressEndpoints(ingressEndpoints))) {

            for (int i = from; i < to && ok; i++) {
                final Op op = ops.get(i);
                final List<Event> expected = apply(reference, op);
                ok = client.verifyOne(cluster, op, expected);
                if (ok) {
                    verified++;
                }
            }
        }

        if (ok) {
            System.out.printf("VERIFIED seed=%d ops=[%d,%d) replies matched=%d reference hash=%016x resting=%d%n",
                    seed, from, to, verified, reference.stateHash(), reference.restingOrders());
        } else {
            System.out.printf("FAILED seed=%d after %d verified ops%n", seed, verified);
            System.exit(1);
        }
    }
}
