{% macro redirected_domain(domain_column) %}
  CASE 
    WHEN {{ domain_column }} LIKE 'www.%' 
    {% if target.type == 'postgres' -%}
    THEN regexp_replace({{ domain_column }}, '^www\.', '')
    ELSE 'www.' || {{ domain_column }}
    {%- else -%}
    THEN REGEXP_REPLACE({{ domain_column }}, '^www\\.', '')
    ELSE CONCAT('www.', {{ domain_column }})
    {%- endif %}
  END
{% endmacro %}