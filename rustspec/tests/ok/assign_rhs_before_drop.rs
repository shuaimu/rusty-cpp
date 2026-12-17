struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn make(id: i32) -> D {
    println!("{}", 100 + id);
    D { id: id }
}

// `x = e` evaluates e first, then drops the old value, then stores.
fn main() {
    let mut x = D { id: 1 };
    x = make(2);
    println!("{}", 0);
}
