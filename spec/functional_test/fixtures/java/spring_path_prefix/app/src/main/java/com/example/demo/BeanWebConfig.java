package com.example.demo;

import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.web.method.HandlerTypePredicate;
import org.springframework.web.servlet.config.annotation.PathMatchConfigurer;
import org.springframework.web.servlet.config.annotation.WebMvcConfigurer;

@Configuration
public class BeanWebConfig {
    @Bean
    public WebMvcConfigurer beanPathMatch() {
        return new WebMvcConfigurer() {
            @Override
            public void configurePathMatch(PathMatchConfigurer c) {
                c.addPathPrefix("/bean", HandlerTypePredicate.forBasePackage("com.example.demo.beanpkg"));
            }
        };
    }
}
