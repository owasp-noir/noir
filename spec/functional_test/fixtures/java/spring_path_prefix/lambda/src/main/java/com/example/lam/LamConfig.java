package com.example.lam;

import org.springframework.context.annotation.Configuration;
import org.springframework.web.method.HandlerTypePredicate;
import org.springframework.web.servlet.config.annotation.PathMatchConfigurer;
import org.springframework.web.servlet.config.annotation.WebMvcConfigurer;

@Configuration
public class LamConfig implements WebMvcConfigurer {
    private final HandlerRegistry registry = new HandlerRegistry();

    @Override
    public void configurePathMatch(PathMatchConfigurer configurer) {
        configurer.addPathPrefix("/first", HandlerTypePredicate.forBasePackage("com.example.lam.first"));
        configurer.addPathPrefix("/lam", cls -> cls.getSimpleName().startsWith("Lam"));
        configurer.addPathPrefix("/reg", registry::accepts);
        configurer.addPathPrefix("/after", HandlerTypePredicate.forBasePackage("com.example.lam.after"));
    }
}
