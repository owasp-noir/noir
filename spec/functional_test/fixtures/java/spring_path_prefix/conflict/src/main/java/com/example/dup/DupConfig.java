package com.example.dup;

import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.web.method.HandlerTypePredicate;
import org.springframework.web.servlet.config.annotation.PathMatchConfigurer;
import org.springframework.web.servlet.config.annotation.WebMvcConfigurer;

@Configuration
public class DupConfig {
    @Bean
    public WebMvcConfigurer one() {
        return new WebMvcConfigurer() {
            @Override
            public void configurePathMatch(PathMatchConfigurer c) {
                c.addPathPrefix("/one", HandlerTypePredicate.forBasePackage("com.example.dup.shared"));
            }
        };
    }

    @Bean
    public WebMvcConfigurer two() {
        return new WebMvcConfigurer() {
            @Override
            public void configurePathMatch(PathMatchConfigurer c) {
                c.addPathPrefix("/two", HandlerTypePredicate.forBasePackage("com.example.dup.shared"))
                        .addPathPrefix("/solo", HandlerTypePredicate.forBasePackage("com.example.dup.solo"));
            }
        };
    }
}
