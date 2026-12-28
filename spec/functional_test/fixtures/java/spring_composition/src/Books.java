package example;

import java.lang.annotation.Retention;
import java.lang.annotation.RetentionPolicy;
import org.springframework.core.annotation.AliasFor;

@Retention(RetentionPolicy.RUNTIME)
@Read
@interface Books {
    @AliasFor(annotation = Read.class, attribute = "route")
    String[] value() default "/books";
}
