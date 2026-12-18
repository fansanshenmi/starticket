package com.starticket.demo;

import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.DefaultApplicationArguments;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.crypto.password.PasswordEncoder;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;

import static org.assertj.core.api.Assertions.assertThat;
import static org.hamcrest.Matchers.contains;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

@SpringBootTest(properties = {
        "app.demo.enabled=true",
        "app.demo.password=DeploymentPassword123",
        "spring.datasource.name=starticket_demo"
})
@ActiveProfiles("test")
@AutoConfigureMockMvc
class DemoDataInitializerTest {

    @Autowired MockMvc mvc;
    @Autowired JdbcTemplate jdbc;
    @Autowired PasswordEncoder passwords;
    @Autowired DemoDataInitializer initializer;

    @Test
    void seedsRealisticEventsPerformancesTiersAndInventory() {
        assertThat(count("SELECT COUNT(*) FROM st_event")).isEqualTo(15);
        assertThat(count("SELECT COUNT(*) FROM st_performance")).isEqualTo(23);
        assertThat(count("SELECT COUNT(DISTINCT category) FROM st_event")).isEqualTo(6);
        assertThat(count("SELECT COUNT(*) FROM st_ticket_tier")).isEqualTo(49);
        assertThat(count("SELECT COUNT(*) FROM st_performance_seat")).isEqualTo(1988);
        assertThat(passwords.matches("DeploymentPassword123",
                jdbc.queryForObject("SELECT password_hash FROM st_user WHERE username = 'admin'", String.class))).isTrue();
        assertThat(count("""
                SELECT COUNT(*) FROM st_performance p
                WHERE NOT EXISTS (SELECT 1 FROM st_performance_seat ps WHERE ps.performance_id = p.id)
                """)).isZero();
    }

    @Test
    void restartingKeepsTheSameShowcaseAndInventory() throws Exception {
        var seats = jdbc.queryForList("SELECT id FROM st_performance_seat ORDER BY id", Long.class);
        initializer.run(new DefaultApplicationArguments());
        assertThat(jdbc.queryForList("SELECT id FROM st_performance_seat ORDER BY id", Long.class)).isEqualTo(seats);
        mvc.perform(get("/api/events").param("size", "9"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.totalElements").value(15))
                .andExpect(jsonPath("$.content[*].title", contains(
                        "像素花园·数字艺术展", "春日序曲·交响音乐会", "悬疑剧《第七排》", "星光电台·现场录制",
                        "校园乐队·冬日来信", "周五不加班·脱口秀", "潮汐实验室·光影展", "原创话剧《末班渡轮》", "星河回声·上海演唱会")));
    }

    @Test
    void restoresConfiguredPasswordForExistingDemoAccount() throws Exception {
        jdbc.update("UPDATE st_user SET password_hash = ? WHERE username = 'admin'",
                passwords.encode("ObsoletePassword123"));

        initializer.run(new DefaultApplicationArguments());

        assertThat(passwords.matches("DeploymentPassword123",
                jdbc.queryForObject("SELECT password_hash FROM st_user WHERE username = 'admin'", String.class))).isTrue();
    }

    private int count(String sql) {
        return jdbc.queryForObject(sql, Integer.class);
    }
}
