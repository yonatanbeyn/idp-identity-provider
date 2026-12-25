package com.idp.portal.web;

import java.time.Instant;
import java.time.ZoneId;
import java.time.format.DateTimeFormatter;

import org.springframework.stereotype.Component;

/** Used from templates as ${@fmt.at(instant)}. */
@Component("fmt")
public class TimeFormat {

    private static final DateTimeFormatter FORMAT =
        DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm").withZone(ZoneId.systemDefault());

    public String at(Instant instant) {
        return instant == null ? "" : FORMAT.format(instant);
    }
}
