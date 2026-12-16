package com.example.storefront.metrics;

import io.micrometer.core.instrument.Meter;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Tag;
import io.micrometer.core.instrument.Timer;
import io.micrometer.core.instrument.config.MeterFilter;
import io.micrometer.core.instrument.distribution.DistributionStatisticConfig;
import org.springframework.beans.factory.SmartInitializingSingleton;
import org.springframework.beans.factory.annotation.Qualifier;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.core.annotation.Order;
import org.springframework.web.servlet.mvc.method.RequestMappingInfo;
import org.springframework.web.servlet.mvc.method.annotation.RequestMappingHandlerMapping;

import java.util.List;

/**
 * Gives every route's 500s a series that starts at 0, for the availability SLOs (docs/slo.md).
 *
 * Micrometer makes a series the first time it's used, so a route's first 500 used to appear in Prometheus as a new
 * series already at 1. rate() and increase() only see a rise between two samples, so that error, and any others before
 * the first scrape, never counted. In the EKS cutover (2026-12-15) three 500s left the cart's budget at 100%.
 */
@Configuration(proxyBeanMethods = false)
class ServerErrorSeries {

    private static final String REQUESTS = "http.server.requests";

    /**
     * Drops the exception's name from the request metrics. It's part of a series' identity, so with it each new kind
     * of exception would start a series of its own at 1. The logs have the exception.
     */
    @Bean
    static MeterFilter requestsWithoutExceptionName() {
        return new MeterFilter() {
            @Override
            public Meter.Id map(Meter.Id id) {
                if (!id.getName().equals(REQUESTS)) {
                    return id;
                }
                return id.replaceTags(id.getTags().stream()
                        .filter(tag -> !tag.getKey().equals("exception") && !tag.getKey().equals("error"))
                        .toList());
            }
        };
    }

    /**
     * Keeps only the SLO buckets (application.yml) on error series, not the percentile histogram's other 70 or so.
     * With those, the series below would nearly double what the app sends to Grafana Cloud, which has a limit. The
     * latency SLO needs the 0.5s bucket: without it every fast 500 would count as a slow checkout.
     *
     * Ordered after Spring Boot's own filter (order 0), which turns the percentile histogram on.
     */
    @Bean
    @Order(1)
    static MeterFilter errorsWithSloBucketsOnly() {
        return new MeterFilter() {
            @Override
            public DistributionStatisticConfig configure(Meter.Id id, DistributionStatisticConfig config) {
                if (!id.getName().equals(REQUESTS) || !"SERVER_ERROR".equals(id.getTag("outcome"))) {
                    return config;
                }
                return DistributionStatisticConfig.builder().percentilesHistogram(false).build().merge(config);
            }
        };
    }

    /**
     * Registers a 500 series for every controller method, before the server takes its first request. The tags must be
     * the ones Spring records a real 500 with, or the real one would get a second series.
     */
    @Bean
    static SmartInitializingSingleton registerErrorSeries(MeterRegistry registry,
            @Qualifier("requestMappingHandlerMapping") RequestMappingHandlerMapping routes) {
        return () -> routes.getHandlerMethods().keySet().forEach(route -> register(registry, route));
    }

    private static void register(MeterRegistry registry, RequestMappingInfo route) {
        // Spring's own /error route has no methods, so it's skipped.
        route.getMethodsCondition().getMethods().forEach(method ->
                route.getPatternValues().forEach(uri -> Timer.builder(REQUESTS)
                        .tags(List.of(
                                Tag.of("method", method.name()),
                                Tag.of("uri", uri),
                                Tag.of("status", "500"),
                                Tag.of("outcome", "SERVER_ERROR")))
                        .register(registry)));
    }
}
