package com.y;

import org.springframework.web.method.HandlerTypePredicate;
import org.springframework.web.servlet.config.annotation.PathMatchConfigurer;
import org.springframework.web.servlet.config.annotation.WebMvcConfigurer;

// No stereotype and nothing creates it: Spring never applies this prefix.
public class LegacyConfig implements WebMvcConfigurer {
    @Override
    public void configurePathMatch(PathMatchConfigurer configurer) {
        configurer.addPathPrefix("/legacy", HandlerTypePredicate.forBasePackage("com.y.api"));
    }
}
