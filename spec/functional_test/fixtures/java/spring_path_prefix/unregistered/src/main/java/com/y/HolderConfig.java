package com.y;

import org.springframework.context.annotation.Bean;
import org.springframework.web.method.HandlerTypePredicate;
import org.springframework.web.servlet.config.annotation.PathMatchConfigurer;
import org.springframework.web.servlet.config.annotation.WebMvcConfigurer;

// A @Bean method of a class that is not itself a bean never runs.
public class HolderConfig {
    @Bean
    public WebMvcConfigurer held() {
        return new WebMvcConfigurer() {
            @Override
            public void configurePathMatch(PathMatchConfigurer c) {
                c.addPathPrefix("/held", HandlerTypePredicate.forBasePackage("com.y.held"));
            }
        };
    }
}
