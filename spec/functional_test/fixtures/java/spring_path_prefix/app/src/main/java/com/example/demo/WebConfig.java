package com.example.demo;

import com.example.demo.annot.MixApi;
import com.example.demo.annot.V2Api;
import com.example.demo.base.BaseApi;
import com.example.demo.classpkg.ClassPkgController;
import org.springframework.context.annotation.Configuration;
import org.springframework.web.method.HandlerTypePredicate;
import org.springframework.web.servlet.config.annotation.PathMatchConfigurer;
import org.springframework.web.servlet.config.annotation.WebMvcConfigurer;

@Configuration
public class WebConfig implements WebMvcConfigurer {
    static final String V3 = "/v3";

    @Override
    public void configurePathMatch(PathMatchConfigurer configurer) {
        configurer.addPathPrefix("/api", HandlerTypePredicate.forBasePackage("com.example.demo.prefixed"));
        configurer.addPathPrefix("/v2", HandlerTypePredicate.forAnnotation(V2Api.class));
        configurer.addPathPrefix("/asg", HandlerTypePredicate.forAssignableType(BaseApi.class))
                .addPathPrefix(V3, HandlerTypePredicate.forBasePackage("com.example.demo.multia", "com.example.demo.multib"));
        configurer.addPathPrefix("/cls", HandlerTypePredicate.forBasePackageClass(ClassPkgController.class));
        configurer.addPathPrefix("/mix", HandlerTypePredicate.builder()
                .basePackage("com.example.demo.mixa")
                .annotation(MixApi.class)
                .build());
    }
}
