package com.example.lam;

public class HandlerRegistry {
    public boolean accepts(Class<?> type) {
        return type.getPackageName().endsWith(".after");
    }
}
