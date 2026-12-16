package com.example.storefront;

import com.example.storefront.cart.CartItemRepository;
import org.junit.jupiter.api.Test;
import org.springframework.dao.DataAccessResourceFailureException;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.test.context.bean.override.mockito.MockitoBean;
import org.springframework.transaction.CannotCreateTransactionException;

import java.util.List;
import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.Mockito.when;

/**
 * The availability SLOs count a route's 5xx with rate(), which can't see a series' first sample. So the first 500
 * must raise a series that Prometheus already has at 0, whatever threw it (metrics/ServerErrorSeries).
 */
class ServerErrorMetricsIntegrationTest extends IntegrationTest {

    @MockitoBean
    CartItemRepository cart;

    /** One test, because the order matters: every series at 0 before any error, then the same series counting them. */
    @Test
    void errorSeriesExistAtZeroBeforeTheFirstErrorAndCountEveryOne() {
        for (String route : List.of("GET /products", "GET /products/{id}", "GET /cart/{cartId}",
                "POST /cart/items", "POST /orders")) {
            assertThat(errorSeries(route)).as(route).singleElement().asString().endsWith(" 0");
        }

        long productId = firstProductId();
        when(cart.save(any())).thenThrow(new DataAccessResourceFailureException("connection closed"))
                .thenThrow(new CannotCreateTransactionException("no connection"));
        assertThat(addToCart(productId)).isEqualTo(HttpStatus.INTERNAL_SERVER_ERROR);
        assertThat(addToCart(productId)).isEqualTo(HttpStatus.INTERNAL_SERVER_ERROR);

        // Two kinds of exception, still one series: a second one would start at 1 and hide its first error.
        assertThat(errorSeries("POST /cart/items")).singleElement().asString().endsWith(" 2");
        // The latency SLO divides the 0.5s bucket by the count, so error series need that bucket, but not the
        // histogram's other 70: Grafana Cloud's free tier has a series limit.
        assertThat(lines("http_server_requests_seconds_bucket{", "POST /cart/items"))
                .anyMatch(line -> line.contains("le=\"0.5\"") && line.endsWith(" 2"))
                .hasSizeLessThan(8);
    }

    private HttpStatus addToCart(long productId) {
        ResponseEntity<String> res = http.postForEntity("/cart/items",
                Map.of("cartId", "test-errors", "productId", productId, "quantity", 1), String.class);
        return HttpStatus.valueOf(res.getStatusCode().value());
    }

    private List<String> errorSeries(String route) {
        return lines("http_server_requests_seconds_count{", route);
    }

    /** The scrape's lines for a route's 500s. Values print as "0" or "0.0" by metric type, so ".0" is cut. */
    private List<String> lines(String prefix, String route) {
        String[] parts = route.split(" ");
        return http.getForObject("/actuator/prometheus", String.class).lines()
                .filter(line -> line.startsWith(prefix) && line.contains("status=\"500\"")
                        && line.contains("method=\"" + parts[0] + "\"") && line.contains("uri=\"" + parts[1] + "\""))
                .map(line -> line.replaceFirst("\\.0$", ""))
                .toList();
    }
}
